#!/usr/bin/env bash
# rail-run.test.sh — hermetic suite for scripts/rail-run.sh (agent-infra#2885).
#
# Run:  bash scripts/rail-run.test.sh
# Exit: 0 when every assertion passes, 1 on any failure. NO network, NO real `gh`, NO real rail:
#       the rail and `gh` are executables in a temp bin/ and all state lives under a temp
#       RAIL_RUN_DIR with a temp HOME.
#
# WHAT THIS SUITE HAS TO PROVE (the defect, not the happy path). #2885's whole failure was that a
# rail STILL WAITING and a rail that produced NO VERDICT looked identical to the caller: the process
# was killed at a tool call's 1800s cap while the rail's own ceiling is 18064s, so a HEALTHY run
# read as a failure and no verdict existed for that head. So most arms below are NEGATIVE — a
# `running` run must never read as landed/refused, `gone-without-verdict` must never read as landed,
# `rc=0` must not be a landing when the artifact disagrees, and an UNREADABLE liveness or PR read
# must abstain instead of guessing in either direction. Each arm names the guard it discriminates:
# remove that guard and the arm fails.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RR="$SCRIPT_DIR/rail-run.sh"
# The interpreter is resolved ONCE and called by absolute path: one arm puts a `bash` stub first on
# PATH to make the launcher's own spawn fail, and that stub must not replace the test's interpreter.
BASH_BIN="${BASH:-$(command -v bash)}"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
assert_rc() { # <want> <got> <label>
  if [ "$2" = "$1" ]; then ok "$3"; else bad "$3 (want rc=$1, got rc=$2)"; fi
}
assert_state() { # <output> <want> <label>
  local got; got="$(printf '%s' "$1" | cut -d' ' -f1)"
  if [ "$got" = "$2" ]; then ok "$3"; else bad "$3 (want state=$2, got '$got' from: $1)"; fi
}
assert_contains() { # <haystack> <needle> <label>
  if printf '%s' "$1" | awk -v s="$2" 'index($0,s){f=1} END{exit(f?0:1)}'; then ok "$3"
  else bad "$3 (missing: $2)"; fi
}
assert_not_contains() { # <haystack> <needle> <label>
  if printf '%s' "$1" | awk -v s="$2" 'index($0,s){f=1} END{exit(f?0:1)}'; then bad "$3 (unexpected: $2)"
  else ok "$3"; fi
}
field() { # <output> <key> -> the value of key= on the state row
  printf '%s' "$1" | awk -v k="$2" '/^[a-z-]+ pr=/{for(i=1;i<=NF;i++){if(index($i,k"=")==1){print substr($i,length(k)+2)}}}'
}
# Does this shell's `printf` have the `%(…)T` time builtin (bash 4.2+) AND answer it with a numeric
# epoch? Both arms that need a shimmed clock guard on this, and they used to carry their own copy of
# the check — two copies that could drift apart, so one definition serves both.
# ⛔ FORKLESS AND PIPELESS ON PURPOSE (#841/#864, and review round 1 of this PR). `printf -v` writes
# into the variable, so NO command substitution is forked; a `$( )` here would fork, and on the
# fork-starved runner the CONCURRENT/STARVED arm models a failing fork leaves the value EMPTY — which
# this probe would then read as "no `%(…)T` builtin" and SKIP both arms, with the suite still exiting
# 0. That is the same false-negative class as the pipe, arriving by a different route.
# The producer is a bash BUILTIN and the old consumer was `grep -q`, which exits on FIRST match: the
# writer then took SIGPIPE, and under `pipefail` the test read that broken pipe as "the builtin is
# absent" too. A `case` consumes the whole value in the shell and needs no pipe and no reader to tear
# down. Measured on bash 5: `$( )` clones once, `printf -v` clones zero.
# bash 3.2 has `printf -v` but not `%(…)T`: it exits 1 and leaves the value empty, which the `case`
# rejects below — so the 3.2 SKIP path (and its "NOT a pass" message) is preserved exactly.
epoch_builtin_ok() {
  local v=""
  printf -v v '%(%s)T' -1 2>/dev/null || v=""
  case "$v" in '' | *[!0-9]*) return 1 ;; esac
  return 0
}

T="$(mktemp -d "${TMPDIR:-/tmp}/rail-run-test.XXXXXX")"
# Stage a flat SUT copy when running inside a linked worktree (#3567).
ORIG_RR="$RR"
. "$SCRIPT_DIR/lib/worktree-trust.sh"
if [ "$(wt_tree_kind "$SCRIPT_DIR")" = "linked" ]; then
  mkdir -p "$T/sut/lib"
  cp "$SCRIPT_DIR/rail-run.sh" "$T/sut/rail-run.sh"
  cp "$SCRIPT_DIR/lib/pid-identity.sh" "$T/sut/lib/pid-identity.sh"
  cp "$SCRIPT_DIR/lib/worktree-trust.sh" "$T/sut/lib/worktree-trust.sh"
  chmod +x "$T/sut/rail-run.sh"
  RR="$T/sut/rail-run.sh"
fi
PIDS=()
cleanup() {
  local p
  for p in ${PIDS[@]+"${PIDS[@]}"}; do [ -n "$p" ] && kill -9 "$p" 2>/dev/null; done
  rm -rf "$T"
}
trap cleanup EXIT

export HOME="$T/home"; mkdir -p "$HOME"
export RAIL_RUN_DIR="$T/state"
export RAIL_RUN_RAIL="$T/bin/rail"
export RAIL_RUN_GH="$T/bin/gh"
# The repo identity is PINNED, so the suite does not depend on this checkout's `origin`: it is a
# canonical part of the key (`start 5` and `start 5 --repo fake/repo` converge), and the gh double
# echoes it back as the URL that pr_state verifies.
export RAIL_RUN_REPO_SLUG="fake/repo"
export FAKE_RAIL_COUNT="$T/rail-count.txt"
export FAKE_RAIL_LOG="$T/rail-was-called.log"
mkdir -p "$T/bin"
: > "$FAKE_RAIL_COUNT"; : > "$FAKE_RAIL_LOG"

# ── the fake rail ─────────────────────────────────────────────────────────────
# FAKE_RAIL_SLEEP      seconds to spend "waiting on CI" (one log line per second: log GROWTH)
# FAKE_RAIL_RC         the exit status it finally returns (default 0)
# FAKE_RAIL_REFUSAL    when set, it prints the rail's own red-tree refusal sentence
# FAKE_RAIL_PIDFILE    where it records its own pid (so a test can signal the RAIL, not the recorder)
# FAKE_RAIL_HOLD       a FILE to wait for before exiting — a RENDEZVOUS, not a duration: the run stays
#                      positively in flight until the test releases it, however long the scheduler
#                      takes to run the other launcher (see the CONCURRENT arm's premise)
# FAKE_RAIL_HOLD_MAX   the bound on that wait (default 300 s), so a test that dies never wedges it
cat > "$T/bin/rail" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_RAIL_LOG"
printf 'x\n' >> "$FAKE_RAIL_COUNT"
[ -n "${FAKE_RAIL_PIDFILE:-}" ] && printf '%s\n' "$$" > "$FAKE_RAIL_PIDFILE"
if [ -n "${FAKE_RAIL_REFUSAL:-}" ]; then
  printf 'admin-merge: ✗ THE TREE THIS PR PRODUCES IS RED — %s\n' "$FAKE_RAIL_REFUSAL"
fi
i=0
while [ "$i" -lt "${FAKE_RAIL_SLEEP:-0}" ]; do
  printf 'admin-merge: … FIRST-CHECKS wait: still RUNNING and PROGRESSING (change #%s)\n' "$((i + 1))"
  sleep 1; i=$((i + 1))
done
if [ -n "${FAKE_RAIL_HOLD:-}" ]; then
  h=0
  while [ ! -f "$FAKE_RAIL_HOLD" ] && [ "$h" -lt "${FAKE_RAIL_HOLD_MAX:-300}" ]; do
    printf 'admin-merge: … RENDEZVOUS hold #%s: still RUNNING\n' "$h"
    sleep 1; h=$((h + 1))
  done
fi
printf 'admin-merge: last words before exiting %s\n' "${FAKE_RAIL_RC:-0}"
exit "${FAKE_RAIL_RC:-0}"
FAKE
chmod +x "$T/bin/rail"

# ── the `gh` double ───────────────────────────────────────────────────────────
# GH_MODE: merged (default) | open | fail | wrongrepo | otherhost | nourl
# It answers with the SAME shape the real `gh pr view --json state,mergedAt,url --jq` produces, and
# the URL names the (repo, PR) it was ASKED for — so the identity check in pr_state is exercised
# rather than bypassed. `wrongrepo` answers MERGED for a DIFFERENT repository: the case that must
# never read as this PR's landing (#2235). `nourl` emits the `-` that `--jq '.url // "-"'` produces
# when gh answers with NO url at all — the read that never reached a comparison.
cat > "$T/bin/gh" <<'GHD'
#!/usr/bin/env bash
repo=""; pr=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) repo="$2"; shift 2 ;;
    --json|--jq) shift 2 ;;
    pr|view) shift ;;
    *) [ -z "$pr" ] && pr="$1"; shift ;;
  esac
done
url="https://github.com/${repo:-ambient/ambient}/pull/${pr:-0}"
case "${GH_MODE:-merged}" in
  merged) printf 'MERGED 2026-10-27T03:56:04Z %s\n' "$url" ;;
  open)   printf 'OPEN - %s\n' "$url" ;;
  wrongrepo) printf 'MERGED 2026-10-27T03:56:04Z https://github.com/someone/else/pull/%s\n' "$pr" ;;
  otherhost) printf 'MERGED 2026-10-27T03:56:04Z https://ghe.example.com/%s/pull/%s\n' "${repo:-x/y}" "$pr" ;;
  nourl)  printf 'MERGED 2026-10-27T03:56:04Z -\n' ;;
  fail)   printf 'HTTP 502: bad gateway\n' >&2; exit 1 ;;
esac
GHD
chmod +x "$T/bin/gh"

# ── helpers ───────────────────────────────────────────────────────────────────
call() { # <verb> [args...] -> "<rc>|<output>"
  local out rc=0
  out="$("$BASH_BIN" "$RR" "$@" 2>&1)" || rc=$?
  printf '%s|%s' "$rc" "$out"
}
poll() { call status "$@"; }
wait_state() { # <want-state> <pr> (--run id) — poll until the state word matches (bounded)
  local want="$1"; shift
  local i=0 out
  while [ "$i" -lt 150 ]; do
    out="$(poll "$@")"
    case "${out#*|}" in "$want "*) printf '%s' "$out"; return 0 ;; esac
    sleep 0.1; i=$((i + 1))
  done
  printf '%s' "$out"; return 1
}
run_id_of() { field "${1#*|}" run; }
rundir() { printf '%s/fake-repo/pr-%s/%s' "$RAIL_RUN_DIR" "$1" "$2"; }
last_argv() { awk 'END{print}' "$FAKE_RAIL_LOG" 2>/dev/null; }
rd_field() { cat "$1/$2" 2>/dev/null | tr -d '\n'; }   # a run-dir field, empty when absent
rail_invocations() { awk -v p="$1" 'index($0, p " ") == 1 || $0 == p {n++} END{print n+0}' "$FAKE_RAIL_LOG" 2>/dev/null; }
craft() { # <pr> <run-name> [k=v ...] — a hand-built run dir, for states no launch can reach
  local pr="$1" name="$2"; shift 2
  local rd="$RAIL_RUN_DIR/fake-repo/pr-$pr/$name"
  mkdir -p "$rd"; printf 'fake/repo\n' > "$rd/repo"
  printf 'admin-merge: … hand-built fixture\n' > "$rd/log"
  printf '%s\n' "$name" > "$RAIL_RUN_DIR/fake-repo/pr-$pr/latest"
  local kv k v
  for kv in "$@"; do k="${kv%%=*}"; v="${kv#*=}"; printf '%s\n' "$v" > "$rd/$k"; done
  printf '%s' "$rd"
}

printf '=== rail-run.sh — start/poll, first-class states (#2885) ===\n'

# ── usage ─────────────────────────────────────────────────────────────────────
OUT="$(call)"; assert_rc 2 "${OUT%%|*}" "USAGE: no verb exits 2"
OUT="$(poll abc)"; assert_rc 2 "${OUT%%|*}" "USAGE: a non-numeric PR is refused before it reaches a path"
OUT="$(call start 0)"; assert_rc 2 "${OUT%%|*}" "USAGE: PR 0 is refused"
OUT="$(poll 5 --bogus)"; assert_rc 2 "${OUT%%|*}" "USAGE: an unexpected status argument is refused, not ignored"
OUT="$(RAIL_RUN_RAIL=/nonexistent/rail call start 5)"; assert_rc 2 "${OUT%%|*}" "USAGE: a missing rail is refused before any state is written"

# ── A: start RETURNS IMMEDIATELY, and the run reads `running` ────────────────
SECONDS=0
OUT="$(FAKE_RAIL_SLEEP=8 call start 101)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
ELAPSED=$SECONDS
assert_rc 0 "$RC" "START: exits 0"
if [ "$ELAPSED" -lt 3 ]; then ok "START: returns at once while the rail waits 8s (elapsed ${ELAPSED}s)"
else bad "START: blocked for ${ELAPSED}s — it must not wait on the rail"; fi
assert_contains "$TXT" "session=own" "START: the recorder is in its OWN session (measured, not claimed)"
assert_contains "$TXT" "poll:" "START: prints the exact poll command"
assert_contains "$TXT" "--run" "START: the printed poll command pins the RUN ID (not merely the newest run)"
RUN1="$(run_id_of "$OUT")"
if [ -n "$RUN1" ] && [ -d "$(rundir 101 "$RUN1")" ]; then
  ok "START: records a run dir (run=$RUN1)"
else bad "START: no run dir for run='$RUN1'"; fi
for f in pid start rail railpid railstart repo started args log; do
  [ -s "$(rundir 101 "$RUN1")/$f" ] || bad "START: $f was not recorded"
done
# ⛔ THE RAIL'S OWN ARGV IS ASSERTED, not assumed. `start_rail` shifts the PR off `$@` before it
# spawns, and a spawn that forwards only the REMAINDER reaches the rail PR-less — it then logs
# "a PR number is required" and exits 2, so every run would analyse nothing while the state machine
# reported a clean refusal. Found by a real-rail smoke run; this arm is why it cannot come back.
RAIL_ARGV="$(last_argv)"
# The PR is the FIRST argument (it was shifted off `$@`, and forwarding only the remainder made the
# rail log `a PR number is required`), and the resolved identity rides along so the rail's TARGET and
# the run's RECORD are one value by construction.
if [ "$RAIL_ARGV" = "101 --repo fake/repo" ]; then
  ok "ARGV: the rail received the PR first AND the resolved identity"
else bad "ARGV: the rail received '$RAIL_ARGV' (want '101 --repo fake/repo')"; fi
PIDS+=("$(cat "$(rundir 101 "$RUN1")/pid" 2>/dev/null || true)")

OUT="$(poll 101)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 10 "$RC" "RUNNING: exit code 10 (still running is its own code, not an error)"
assert_state "$TXT" running "RUNNING: the state word is 'running'"
assert_not_contains "$TXT" "landed" "RUNNING: never reported as landed"
assert_not_contains "$TXT" "gone-without-verdict" "RUNNING: never reported as no-verdict"
B1="$(field "$TXT" log_bytes)"
sleep 1.3
OUT="$(poll 101)"; TXT="${OUT#*|}"; B2="$(field "$TXT" log_bytes)"
if [ "${B2:-0}" -gt "${B1:-0}" ]; then
  ok "RUNNING: the poll shows LOG GROWTH (${B1} -> ${B2} bytes), not a cached verdict"
else bad "RUNNING: log_bytes did not grow (${B1:-?} -> ${B2:-?})"; fi
assert_state "$TXT" running "RUNNING: still 'running' after the log grew"

# ── B: a LIVE run blocks a second start (one rail per PR), decided on evidence
OUT="$(call start 101)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "DUPLICATE: a second start while one is live exits 3"
assert_contains "$TXT" "may still be alive" "DUPLICATE: says the existing run may still be alive"
N="$(wc -l < "$FAKE_RAIL_COUNT" | tr -d '[:space:]')"
assert_rc 1 "$N" "DUPLICATE: exactly ONE rail invocation ever reached the rail"

# ── B2: two CONCURRENT starts still produce ONE rail (the claim is atomic) ───
# Without an atomic claim this is check-then-act: both probe, both see nothing, both launch, and the
# PR gets TWO merge attempts. Sequential arms cannot see that, so this one races the two starts.
#
# ⛔ THE WINNER'S RUN HAS TO STILL BE IN FLIGHT WHEN THE LOSER LOOKS — otherwise this arm is asserting
# an INTERLEAVING it does not control, not the property it names. The fake rail is INSTANT, so a start
# whose run has already written its `rc` is LEGITIMATELY no longer in flight (`prev_in_flight` returns 1
# on an exit status, and this file's own DUPLICATE arm says so). A loser that is merely SCHEDULED late
# then reads a FINISHED run — a new start over a finished run is legal, it is not a race — launches its
# own rail, and reddens "exactly ONCE" on a CORRECT implementation. Measured at ea0b056bb (CI run
# 43195539277, bash-shard 4): `want rc=1, got rc=2` and `got rc=0 and rc=0`, twice in one run and only
# on the runner (this box is fast enough to keep the pair inside the launcher's few-instruction window).
# ⛔ A DURATION CANNOT ENFORCE THAT PREMISE — A RENDEZVOUS CAN. FAKE_RAIL_SLEEP=6 was the first attempt:
# six seconds of grace for the loser's launcher to be SCHEDULED, which is a guess about the runner. Under
# a starved runner (measured 2026-11-30, CI run 46529430418 shard (1): the pair released together, the
# barrier row GREEN, and still `want rc=1, got rc=2` + `got rc=0 and rc=0`) the loser is scheduled after
# that grace, reads a FINISHED winner, and legally launches — so a correct implementation reddens on a
# scheduling delay. FAKE_RAIL_HOLD is the same premise made TRUE instead of hoped for: the winner's run
# stays positively in flight (its RECORDER alive, `prev_in_flight` answering on the recorder pid) until
# THIS TEST releases it, which it does only after BOTH launchers have exited with their verdict. Then the
# only reachable shapes are the two legal ones below, whatever the runner does with the scheduler.
#
# The GO file is a start BARRIER: both launchers are RELEASED together instead of being separated by
# this shell's own fork/exec cost. That is what keeps the arm able to catch a claim-less
# (check-then-act) rewrite — both probes must be able to see NO run, or the mutant escapes by reading
# the winner's `latest` and being refused for the right answer.
# ⛔ THE GO FILE MUST NOT EXIST WHEN THE WAITERS FORK. An earlier revision CREATED it here
# (`: > "$T/race-go"`), which PRE-RELEASED both subshells on their first test — the barrier was
# inert, the release was still fork-ordered, and no edit could ever redden it (review P2-1 at
# a35ad9570f). The write belongs on the RELEASE line below and nowhere else.
rm -f "$T/race-go"
# ⛔ THE HOLD FILE MUST NOT EXIST EITHER, for the same reason as the GO file: a stale `race-done` from an
# earlier arm (or from a previous run of this one) would pre-release the winner and silently restore the
# scheduling guess this arm exists to remove.
rm -f "$T/race-done"
( while [ ! -f "$T/race-go" ]; do sleep 0.01; done
  FAKE_RAIL_HOLD="$T/race-done" RAIL_RUN_RAIL="$T/bin/rail" "$BASH_BIN" "$RR" start 301 > "$T/c1.out" 2>&1; echo $? > "$T/c1.rc" ) &
( while [ ! -f "$T/race-go" ]; do sleep 0.01; done
  FAKE_RAIL_HOLD="$T/race-done" RAIL_RUN_RAIL="$T/bin/rail" "$BASH_BIN" "$RR" start 301 > "$T/c2.out" 2>&1; echo $? > "$T/c2.rc" ) &
sleep 0.2
# ⛔ THE BARRIER IS ASSERTED, NOT ASSUMED: while it is still CLOSED, no launcher may have reached the
# rail. On the pre-released form the two starts ran at fork time and this row counted invocations
# already, so the arm now discriminates the construct it is built on.
# ⛔ `C_OK` IS ARMED BEFORE THE BARRIER ROW, because the barrier is part of this arm's evidence: a red
# there means the CONSTRUCT the arm is built on broke (a pre-released `race-go` — the a35ad9570f
# regression), and a red that prints no witness is the undiagnosable shape the witness exists to end.
C_OK=1
BARR="$(rail_invocations 301)"
if [ "$BARR" = 0 ]; then
  ok "CONCURRENT: the start barrier HELD — neither launcher reached the rail before release"
else bad "CONCURRENT: the start barrier did NOT hold — $BARR rail invocation(s) before release"; C_OK=0; fi
: > "$T/race-go"
wait
C1="$(cat "$T/c1.rc" 2>/dev/null || echo x)"; C2="$(cat "$T/c2.rc" 2>/dev/null || echo x)"
# ⛔ RELEASE THE WINNER ONLY HERE — after BOTH launchers have returned their verdict, so every probe the
# loser made happened while the winner's run was positively in flight. Releasing earlier (or letting the
# rail exit on a duration) is what made this arm grade the scheduler instead of the claim.
: > "$T/race-done"
# ⛔ AND THE INVOCATION COUNT IS READ ONLY AFTER EVERY LAUNCHED RUN HAS REACHED ITS VERDICT. A rail
# writes its invocation line at ENTRY, but `start` returns as soon as the recorder's pid lands — so a
# spawned-but-not-yet-exec'd rail has written nothing, and reading the count here graded the SCHEDULER a
# second time: a mutant could pass the count row by luck, and a starved runner could redden it with
# `got rc=0`. Every recorder writes `rc` when its rail exits (`rail-run.sh`'s `.rc.tmp` → `rc`), and a
# rail cannot exit before its entry line, so "every run dir under pr-301 has an rc" is the point after
# which the count is FINAL. The bound is 60 s (1200 × 0.05 s) ON PURPOSE: `FAKE_RAIL_SLEEP` is no longer
# set for these launchers (the hold carries the in-flight premise, and nothing in this arm asserts that
# rail's log growth), so the whole budget belongs to the recorder's spawn. With the old 6 s sleep the arm
# spent 60 % of a 10 s bound on itself and left ~4 s of margin, so a recorder descheduled past that
# reddened the arm with `count is UNKNOWN` over a CORRECT claim (reproduced: a 4.5 s spin in `exec_rail`
# → 2/2 red at the 10 s bound). A single scheduler stall below a minute now lands inside it.
RDIR301="$RAIL_RUN_DIR/fake-repo/pr-301"
i=0; RC_WAIT_EXPIRED=1
while [ "$i" -lt 1200 ]; do
  pending=0
  for d in "$RDIR301"/*/; do
    [ -d "$d" ] || continue
    [ -f "$d/rc" ] || pending=1
  done
  if [ "$pending" = 0 ]; then RC_WAIT_EXPIRED=0; break; fi
  sleep 0.05; i=$((i + 1))
done
CONC="$(rail_invocations 301)"
# ⛔ THE BOUND MUST FAIL CLOSED, NOT PUBLISH A COUNT IT CANNOT KNOW. If the bound expires with a run dir
# still lacking `rc`, a launched-but-not-yet-exec'd rail has written nothing — exactly the state the wait
# above exists to rule out — so the count is NOT final and asserting `exactly ONCE` on it grades the
# scheduler again, only inverted (green over a second rail that writes later, or red over a stalled
# winner whose own entry line is simply late). An unproven count is reported as UNKNOWN.
if [ "$RC_WAIT_EXPIRED" = 1 ]; then
  bad "CONCURRENT: a run dir still had no verdict after ${i}×0.05 s, so the invocation count is UNKNOWN (counted $CONC) — this arm cannot grade the claim"
  C_OK=0
elif [ "$CONC" = 1 ]; then ok "CONCURRENT: two racing starts reach the rail exactly ONCE"
else bad "CONCURRENT: two racing starts reach the rail exactly ONCE (want rc=1, got rc=$CONC)"; C_OK=0; fi
if { [ "$C1" = 0 ] && [ "$C2" = 3 ]; } || { [ "$C1" = 3 ] && [ "$C2" = 0 ]; }; then
  ok "CONCURRENT: exactly one start won (rc=0) and the other refused (rc=3)"
else bad "CONCURRENT: want one rc=0 and one rc=3, got rc=$C1 and rc=$C2"; C_OK=0; fi
# ── the WITNESS, printed ONLY when this arm is red ───────────────────────────────────────────────────
# The two rows above print counts and exit statuses and nothing else, so a red on the runner could not be
# diagnosed from the log at all: the previous lane could measure the symptom, never the mechanism, and the
# shard stayed red on main. Each launcher's OWN stderr says which branch it took ("has just begun",
# "already in flight", or a launch line), and the run-state directory says how many runs were created.
if [ "$C_OK" = 0 ]; then
  printf '     │ WITNESS — each launcher is a separate process, and its own stderr names the branch it took:\n'
  for f in c1 c2; do
    printf '     │   %s.out (rc=%s):\n' "$f" "$(cat "$T/$f.rc" 2>/dev/null || echo x)"
    sed -n '1,20p' "$T/$f.out" 2>/dev/null | sed 's/^/     │     /'
  done
  # ⛔ THE PATH IS `rundir`'s REDUCED FORM, NOT THE RAW SLUG. The state dir is
  # `$RAIL_RUN_DIR/fake-repo/pr-301` (the slug's `/` becomes `-`); reading `fake/repo/pr-301` finds
  # nothing and the block below then reports an EMPTY run list and `claim present: no` for a live run —
  # a diagnostic that lies confidently in the one situation it is printed for. (Measured while writing
  # this change: the raw-slug form did exactly that, and it read as a missing-claim signature.)
  #
  # Run DIRS only, listed WITH THE SHELL rather than `find -printf`: `-printf` is GNU-only, and this
  # suite runs on macOS too, where BSD `find` has no such predicate (a witness that errors is not a
  # witness). The `*/` GLOB matches directories only, and a leading dot is not a glob match, so
  # `.starting` (reported separately below) cannot appear as a run either.
  PR301="$RDIR301"
  printf '     │   run dirs: %s\n' "$(for d in "$PR301"/*/; do [ -d "$d" ] && printf '%s ' "$(basename "$d")"; done)"
  printf '     │   latest: %s\n' "$(cat "$PR301/latest" 2>/dev/null || echo '(none)')"
  # ⛔ `claim present: no` IS THE EXPECTED READING ON A CORRECT RUN, NOT EVIDENCE. Every launcher releases
  # its claim on EXIT (`release_claim`), so by the time this prints the winner's claim is gone whether or
  # not the loser ever saw it — the row is CONTEXT, and the branch each launcher actually took is in its
  # own output above ("has just begun" / "already in flight" / a launch line). Without this caveat the
  # row reads as the missing-claim signature and sends the next lane after a bug that cannot exist.
  printf '     │   claim present now: %s (expected "no" — claims are released on exit; NOT evidence the loser saw none)\n' "$([ -d "$PR301/.starting" ] && echo yes || echo no)"
fi
RD301="$(rundir 301 "$(cat "$RAIL_RUN_DIR/fake-repo/pr-301/latest")")"
# ⛔ ONLY A PID THAT IS STILL ALIVE MAY ENTER `PIDS`. This arm now blocks until every run reached its
# verdict, so both recorded pids have EXITED by this line (the recorder writes `rc` after its rail
# exits) — and `cleanup` `kill -9`s every entry unconditionally, so a stale pid recycled by the time the
# suite ends would take a stray SIGKILL (worst case this shell's own, turning exit 0/1 into 137). Before
# the arm waited for the verdict the 6 s rail was still running here, which is why the unconditional
# append was harmless; testing liveness restores that property as a FACT rather than as a side effect.
for p in "$(cat "$RD301/pid" 2>/dev/null || true)" "$(cat "$RD301/railpid" 2>/dev/null || true)"; do
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null && PIDS+=("$p")
done

# ── B3: the CONCURRENT claim under a STARVED RUNNER'S READ FAILURES ─────────────────────────────────
# The arm above races two starts on a healthy box. CI shard (6) was red on it anyway, and the only
# witness said the launchers used DIFFERENT run ids and one of them lost its `latest` publish
# (`mv: cannot stat …/.latest.tmp`) — so BOTH held the claim. Mechanism, measured 2026-12-01 on
# `origin/main`'s rail-run.sh: bash RETRIES a fork that fails, so on a starved runner `date +%s` is a
# SLOW, sometimes failing read — and the claim's `created` epoch was written through it, which stretched
# the pid-less window to the length of that fork. The racing launcher's OWN age read failed at the same
# moment (`stat`), and an unreadable age was answered "not young" = STALE = permission to delete a LIVE
# claim. Both launchers then ran a rail: two merge attempts on one head.
# ⛔ THESE SHIMS ARE THE RUNNER, NOT A WEAKENED ASSERTION. Nothing about the property changes: exactly
# one start may win, exactly one rail may run. `date` fails ONLY for `+%s` (the epoch read the guard uses)
# and delegates every other form, because the run id needs `date -u` and that is not the read under test;
# `stat` fails entirely, which is the second read a fork-starved shell loses at the same moment.
# ⛔ MEASURED, BOTH WAYS: `origin/main`'s rail-run.sh is defeated 6/6 under these shims (two run dirs,
# two rail invocations, `rc=0`/`rc=0`); this tree is 0/6. The unshimmed arm above stays as the control
# that the property holds on a healthy box too.
if epoch_builtin_ok; then
  mkdir -p "$T/bin-starved"
  REAL_DATE="$(command -v date)"
  cat > "$T/bin-starved/date" <<SHIM
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in +%s) printf 'date: fork: Resource temporarily unavailable\\n' >&2; exit 1 ;; esac; done
exec "$REAL_DATE" "\$@"
SHIM
  cat > "$T/bin-starved/stat" <<SHIM
#!/usr/bin/env bash
printf 'stat: fork: Resource temporarily unavailable\\n' >&2; exit 1
SHIM
  chmod +x "$T/bin-starved/date" "$T/bin-starved/stat"
  rm -f "$T/race-go" "$T/race-done"
  ( while [ ! -f "$T/race-go" ]; do sleep 0.01; done
    PATH="$T/bin-starved:$PATH" FAKE_RAIL_HOLD="$T/race-done" RAIL_RUN_RAIL="$T/bin/rail" "$BASH_BIN" "$RR" start 302 > "$T/s1.out" 2>&1; echo $? > "$T/s1.rc" ) &
  ( while [ ! -f "$T/race-go" ]; do sleep 0.01; done
    PATH="$T/bin-starved:$PATH" FAKE_RAIL_HOLD="$T/race-done" RAIL_RUN_RAIL="$T/bin/rail" "$BASH_BIN" "$RR" start 302 > "$T/s2.out" 2>&1; echo $? > "$T/s2.rc" ) &
  sleep 0.2
  : > "$T/race-go"
  wait
  : > "$T/race-done"
  RDS="$RAIL_RUN_DIR/fake-repo/pr-302"
  i=0; S_EXPIRED=1
  while [ "$i" -lt 1200 ]; do
    pending=0
    for d in "$RDS"/*/; do [ -d "$d" ] || continue; [ -f "$d/rc" ] || pending=1; done
    if [ "$pending" = 0 ]; then S_EXPIRED=0; break; fi
    sleep 0.05; i=$((i + 1))
  done
  S_C="$(rail_invocations 302)"; S1="$(cat "$T/s1.rc" 2>/dev/null || echo x)"; S2="$(cat "$T/s2.rc" 2>/dev/null || echo x)"
  if [ "$S_EXPIRED" = 1 ]; then
    bad "CONCURRENT/STARVED: no verdict after ${i}×0.05 s — the invocation count is UNKNOWN"
  elif [ "$S_C" = 1 ]; then ok "CONCURRENT/STARVED: a FAILING clock+stat read does not defeat the claim (exactly ONCE)"
  else bad "CONCURRENT/STARVED: claim DEFEATED under a failing clock+stat read (want rc=1, got rc=$S_C)"; fi
  if { [ "$S1" = 0 ] && [ "$S2" = 3 ]; } || { [ "$S1" = 3 ] && [ "$S2" = 0 ]; }; then
    ok "CONCURRENT/STARVED: exactly one start won (rc=0) and the other refused (rc=3)"
  else bad "CONCURRENT/STARVED: want one rc=0 and one rc=3, got rc=$S1 and rc=$S2"; fi
  # ⛔ AND NO PUBLISH WAS LOST. The pre-fix defect ALSO silently dropped one launcher's `latest` publish
  # through the SHARED `.latest.tmp` (CI: `mv: cannot stat …/.latest.tmp`), which hides that run from
  # `status` and from the duplicate guard. A publish that failed is never a run that never started.
  # ⛔ HONEST ABOUT WHAT THESE TWO ROWS GRADE: with the claim fixed only ONE launcher ever publishes, so
  # they do not discriminate the pre-fix defect (they pass on `origin/main`'s script too — measured). They
  # are REGRESSION GUARDS for a future edit that publishes twice or leaves `latest` dangling; the arms
  # that grade the FAILED-publish path and the shared-temp COLLISION are PUBLISH and PUBLISH-RACE,
  # further down. ⛔ Do not "strengthen" this row: one launcher past the claim cannot grade a race.
  LOST=0
  for f in s1 s2; do
    if grep -qE 'cannot stat|publish FAILED' "$T/$f.out" 2>/dev/null; then LOST=1; fi
  done
  if [ "$LOST" = 0 ]; then ok 'CONCURRENT/STARVED: neither launcher lost its `latest` publish'
  else bad 'CONCURRENT/STARVED: a launcher LOST its `latest` publish (see s1.out/s2.out)'; fi
  LATEST_VAL="$(cat "$RDS/latest" 2>/dev/null || true)"
  if [ -n "$LATEST_VAL" ] && [ -d "$RDS/$LATEST_VAL" ]; then
    ok "CONCURRENT/STARVED: \`latest\` names an existing run dir"
  else bad "CONCURRENT/STARVED: \`latest\` does not name an existing run dir (got '$LATEST_VAL')"; fi
  if [ "$S_C" != 1 ] || [ "$LOST" = 1 ] || [ "$S1" = x ] || [ "$S2" = x ]; then
    for f in s1 s2; do
      printf '     │   %s.out (rc=%s):\n' "$f" "$(cat "$T/$f.rc" 2>/dev/null || echo x)"
      sed -n '1,20p' "$T/$f.out" 2>/dev/null | sed 's/^/     │     /'
    done
  fi
else
  printf '  ⏭️  CONCURRENT/STARVED: SKIPPED — this shell has no `printf %%(…)T` builtin (bash 3.2/macOS),\n'
  printf '      so the fork-free clock this arm grades is not the one in force here. NOT a pass.\n'
fi

# ── B4: an ABANDONED claim + two racing starts still produce ONE rail ────────────────────────────
# ⛔ THIS ARM IS THE ONE THE CLEAR-DIRECTORY DEFECT WAS MEASURED ON (review round 3). The old clear
# path did `rm -rf "$CLAIM"` and then re-`mkdir`d it. Two launchers that BOTH judged the same
# pre-existing abandoned claim therefore went: A rm → A mkdir → A writes `created`; B rm (removing A's
# FRESH claim) → B mkdir → B writes its own. Both then held a claim, both launched: TWO rails on one
# PR — the exact consumer-visible outcome the claim exists to prevent (18 of 40 iterations on this
# tree's own script; two run dirs, `rc=0`/`rc=0`, and both launchers printing the SAME stale `created`,
# which is only reachable if the later `rm` removed the earlier fresh claim).
# The fix renames the judged claim aside (atomic: at most one racer wins) and verifies the moved node is
# the one it judged before deleting it, so a fresh `mkdir` that lands in between is put BACK and that
# launcher refuses. ⛔ THE ARM LOOPS because the defect is a WINDOW, not a value: one iteration can pass
# on a correct implementation AND on the bug, so the row is a property over the whole loop (8 iterations
# at the measured rate ⇒ the bug is caught with ~99% probability, and a CLEAN 8/8 says the window is
# closed rather than that one run happened to win). Every iteration uses its OWN PR key, so a leftover
# from the previous one cannot grade this one (the mistake the AGE3 arm documents).
B4_ITERS=8; B4_MULTI=0; B4_ZERO=0; B4_RC_BAD=0; B4_BAD=()
B4_WITNESS=""
k=1
while [ "$k" -le "$B4_ITERS" ]; do
  PK=$((330 + k)); PKDIR="$RAIL_RUN_DIR/fake-repo/pr-$PK"
  rm -rf "$PKDIR"; mkdir -p "$PKDIR/.starting"
  # An ABANDONED claim: no pid, and a `created` epoch well past CLAIM_MAX — the shape a launcher killed
  # between its `mkdir` and its `created` write leaves behind.
  printf '%s\n' "$(( $(date +%s) - 600 ))" > "$PKDIR/.starting/created"
  rm -f "$T/race-go" "$T/race-done"
  ( while [ ! -f "$T/race-go" ]; do sleep 0.01; done
    FAKE_RAIL_HOLD="$T/race-done" RAIL_RUN_RAIL="$T/bin/rail" "$BASH_BIN" "$RR" start "$PK" > "$T/b4-$k-1.out" 2>&1; echo $? > "$T/b4-$k-1.rc" ) &
  ( while [ ! -f "$T/race-go" ]; do sleep 0.01; done
    FAKE_RAIL_HOLD="$T/race-done" RAIL_RUN_RAIL="$T/bin/rail" "$BASH_BIN" "$RR" start "$PK" > "$T/b4-$k-2.out" 2>&1; echo $? > "$T/b4-$k-2.rc" ) &
  sleep 0.15
  : > "$T/race-go"
  wait
  : > "$T/race-done"
  i=0
  while [ "$i" -lt 400 ]; do
    pend=0
    for d in "$PKDIR"/*/; do [ -d "$d" ] || continue; [ -f "$d/rc" ] || pend=1; done
    [ "$pend" = 0 ] && break
    sleep 0.05; i=$((i + 1))
  done
  B4C="$(rail_invocations "$PK")"
  B41="$(cat "$T/b4-$k-1.rc" 2>/dev/null || echo x)"; B42="$(cat "$T/b4-$k-2.rc" 2>/dev/null || echo x)"
  BADK=0
  # ⛔ TWO FAILURE SHAPES, TWO MEANINGS — they are counted separately because conflating them sends the
  # next reader after the wrong defect. `rails>1` is the DOUBLE RAIL (two merge attempts on one head: the
  # A-class defect this arm exists for). `rails=0` with `rc=3`/`rc=3` is the fail-CLOSED residual: the
  # steal caught a claim another start had just created, put it back and refused, and that start had
  # already lost its directory — so nothing launched. It costs a retry, never a second merge, and the arm
  # reports it as what it is rather than as "more than one rail".
  if [ "$B4C" -gt 1 ]; then B4_MULTI=$((B4_MULTI + 1)); BADK=1
  elif [ "$B4C" -eq 0 ]; then B4_ZERO=$((B4_ZERO + 1)); BADK=1; fi
  if ! { [ "$B41" = 0 ] && [ "$B42" = 3 ]; } && ! { [ "$B41" = 3 ] && [ "$B42" = 0 ]; }; then
    B4_RC_BAD=$((B4_RC_BAD + 1)); BADK=1
  fi
  if [ "$BADK" = 1 ]; then
    B4_BAD+=("$k")
    B4_WITNESS="$B4_WITNESS pr-$PK(rails=$B4C rc=$B41/$B42)"
  fi
  k=$((k + 1))
done
if [ "$B4_MULTI" = 0 ]; then
  ok "STEAL: an ABANDONED claim never gives two racing starts a SECOND rail ($B4_ITERS iterations)"
else bad "STEAL: $B4_MULTI of $B4_ITERS racing pairs on an abandoned claim ran MORE than one rail —$B4_WITNESS"; fi
if [ "$B4_ZERO" = 0 ] && [ "$B4_RC_BAD" = 0 ]; then
  ok "STEAL: and every iteration ends one winner (rc=0) and one refusal (rc=3)"
else bad "STEAL: $B4_ZERO of $B4_ITERS pairs launched NO rail (both refused: the fail-closed steal residual, a retry cost, not a second merge) and $B4_RC_BAD pair(s) ended in another shape —$B4_WITNESS"; fi
# ⛔ THE WITNESS PRINTS EACH FAILING PAIR'S OWN STDERR. The pre-fix shape is diagnosed from those lines:
# both launchers report the SAME abandoned `created` (so both judged the same claim) and both reach the
# publish/launch line (so both held one afterwards) — that pair of statements is what names the defect.
if [ "${#B4_BAD[@]}" != 0 ]; then
  for k in "${B4_BAD[@]}"; do
    for f in "b4-$k-1" "b4-$k-2"; do
      printf '     │   %s.out (rc=%s):\n' "$f" "$(cat "$T/$f.rc" 2>/dev/null || echo x)"
      sed -n '1,12p' "$T/$f.out" 2>/dev/null | sed 's/^/     │     /'
    done
    printf '     │   run dirs: %s\n' "$(for d in "$RAIL_RUN_DIR/fake-repo/pr-$((330 + k))"/*/; do [ -d "$d" ] && printf '%s ' "$(basename "$d")"; done)"
  done
fi

# ── CLOCK: the claim's `created` is written by the FORKLESS clock ─────────────────────────────────
# ⛔ THIS ARM GRADES THE WRITE ITSELF, WHICH NO OTHER ARM DOES. Review round 3 measured the gap exactly:
# reverting ONLY the two `created` writes back to `$(date +%s)` left the THEN-CURRENT suite green (269 of 269 rows, before the STEAL/CLOCK/TR-RELEASE rows below existed — the totals have grown since), because the
# CONCURRENT/STARVED arm reddens on the FAIL-CLOSED half alone (the loser hits `younger_than` rc 2 and
# refuses, which that row accepts). So `docs/ops/rail-run.md` could not honestly say the suite grades
# the fork-free clock, and a later "simplify `now_epoch` away" edit would have been green everywhere.
# `CLAIM_KEEP=1` is the claim's own retained-claim seam (`rail-run.sh`, the survived-SIGKILL path): the
# claim normally disappears in the EXIT trap, so keeping it is the only way to READ BACK the value the
# launcher wrote. The `date` shim fails ONLY `+%s` (the epoch read under test) and delegates every other
# form, so the run id and the `started` stamp still work.
if epoch_builtin_ok; then
  rm -rf "$RAIL_RUN_DIR/fake-repo/pr-182"
  OUT="$(PATH="$T/bin-starved:$PATH" CLAIM_KEEP=1 FAKE_RAIL_SLEEP=6 "$BASH_BIN" "$RR" start 182 2>&1)"; RC=$?
  assert_rc 0 "$RC" "CLOCK: a start still FORMS its claim when the epoch read fails"
  CREATED="$(cat "$RAIL_RUN_DIR/fake-repo/pr-182/.starting/created" 2>/dev/null | tr -d '\r\n')"
  NOWR="$(date +%s)"
  if [ -n "$CREATED" ] && [ "$((NOWR - CREATED))" -ge 0 ] && [ "$((NOWR - CREATED))" -le 10 ]; then
    ok "CLOCK: the claim's created epoch is written by the FORKLESS clock (a failing \`date +%s\` cannot empty it)"
  else
    bad "CLOCK: the claim's created epoch is '${CREATED:-<empty>}' — a failing \`date +%s\` emptied the pid-less window's bound. Is the fork-free clock still used?"
  fi
  PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-182/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")
  rm -rf "$RAIL_RUN_DIR/fake-repo/pr-182/.starting"
else
  printf '  ⏭️  CLOCK: SKIPPED — this shell has no `printf %%(…)T` builtin (bash 3.2/macOS); there the\n'
  printf '      clock fallback IS `date`, so a failing epoch read is not a defect this arm can grade. NOT a pass.\n'
fi

# ── PUBLISH: a `latest` publish that cannot happen REFUSES the launch, and spawns NO rail ──────────
# ⛔ A PUBLISH THAT DID NOT HAPPEN IS NOT A RUN THAT DID NOT START: it is a run that neither `status`
# nor the duplicate guard can see, because `latest` is the only evidence `prev_in_flight` has for "an
# existing run may still be alive". Before this change the publish was `printf … && mv -f …`, so a
# failed rename SILENTLY continued and the rail was spawned anyway (CI: `mv: cannot stat …, No such file
# or directory` in the losing launcher's output, which then printed `started`). It must now fail closed.
# The failure is injected at the RENAME rather than by permissions, so the arm grades the guard and not
# the filesystem: a `mv` whose only `latest` call fails.
mkdir -p "$T/bin-badmv"
REAL_MV="$(command -v mv)"
cat > "$T/bin-badmv/mv" <<SHIM
#!/usr/bin/env bash
case "\$*" in *"/latest") printf 'mv: cannot stat the temporary pointer: No such file or directory\n' >&2; exit 1 ;; esac
exec "$REAL_MV" "\$@"
SHIM
chmod +x "$T/bin-badmv/mv"
n_before="$(rail_invocations 159)"
OUT="$(PATH="$T/bin-badmv:$PATH" FAKE_RAIL_SLEEP=1 call start 159)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 5 "$RC" 'PUBLISH: a `latest` publish that cannot be renamed REFUSES the launch (exit 5)'
assert_contains "$TXT" "publish FAILED" "PUBLISH: and says which step failed"
assert_contains "$TXT" "neither \`status\` nor the duplicate guard could see" "PUBLISH: and why a missing publish is fatal"
if [ "$(rail_invocations 159)" = "$n_before" ]; then ok "PUBLISH: NO rail was spawned for a run nothing can see"
else bad "PUBLISH: a rail was spawned for an invisible run"; fi
# …and the claim was RELEASED by the EXIT trap, so the refusal is not a dead end: the next start works.
# ⛔ THE `disappeared` CHECK IS MADE **HERE**, IMMEDIATELY AFTER THE FAILED LAUNCH — not after the retry
# below. Measured: with the check placed after the second start, the row CANNOT fail (that start's own
# success path releases the claim), and deleting `trap release_claim EXIT` from rail-run.sh left all six
# PUBLISH rows green — because the abandoned claim carries this launcher's now-dead pid and the retry
# clears it through the proven-gone path. A row that cannot fail is not a row.
if [ -d "$RAIL_RUN_DIR/fake-repo/pr-159/.starting" ]; then bad "PUBLISH: the failed launch LEFT its claim behind (every later start would refuse)"
else ok "PUBLISH: the failed launch released its claim (the EXIT trap ran)"; fi
OUT="$(FAKE_RAIL_SLEEP=1 call start 159)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "PUBLISH: and the next start is not blocked"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-159/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── PUBLISH-RACE: TWO writers publishing into ONE state dir must BOTH rename successfully ──────────
# ⛔ THIS IS THE ARM THAT GRADES THE UNIQUE-TEMP CHANGE, AND IT EXISTS BECAUSE THE ONE ABOVE CANNOT.
# `publish_latest` used the FIXED `$dir/.latest.tmp`; two launchers past the claim collided on it and
# the loser's `mv` found nothing (`mv: cannot stat …/.latest.tmp`) so its publish SILENTLY did not
# happen — hiding that run from `status` and from the duplicate guard (CI shard (6) 2026-12-01, job
# 142350296260). CONCURRENT/STARVED cannot see that: with the claim fixed only ONE launcher ever gets
# past it, so there is only ever one publisher and a SHARED temp path has nothing to collide with.
# Measured: reverting `$$` out of the temp name leaves CONCURRENT/STARVED green (307 passed), which is
# the no-op-gate class. So the collision is graded here, DIRECTLY: two real writer PROCESSES, one dir.
#
# ⛔ THE RACE IS ORDERED BY A BARRIER, NOT BY TIMING — IN BOTH DIRECTIONS. "Start two in the background"
# is worthless: the collision window is microseconds wide, so it passes on a fast box and proves nothing,
# and it flakes on a slow one. The injected `mv` therefore orders BOTH renames (a file handshake, each
# wait bounded so it can never hang), and the order it enforces is the one that makes the pre-fix outcome
# CERTAIN: writer 2 does not rename until writer 1 HAS ALREADY WRITTEN its temp, and writer 1 does not
# rename until writer 2's rename has COMPLETED. So writer 1 always renames a temp 2 has consumed.
# ⛔ ONE-SIDED, THIS ARM IS FLAKY AND WAS MEASURED SO (review round 1): with only writer 1 waiting, a
# writer 1 that is slow to its WRITE lets 2 rename first and write a fresh temp after it — pre-fix code
# then passes the arm it exists to fail. Ordering 2's rename behind 1's write closes that window; the
# remaining bound expiry (a writer that never arrives) falls back to the un-ordered race, which reds
# nothing it should not and cannot be reached on a working shell.
# ⛔ AND EACH WRITER IS A SEPARATE PROCESS ON PURPOSE: bash keeps `$$` CONSTANT across subshells, so two
# `( … )` writers of this suite would share `$$` and the fix's `$$`-suffixed temp would collide with
# itself — the arm would fail on the CORRECT code. A new `bash` process per writer is also what the real
# script has (two launchers, two pids).
# ⛔ IT GRADES THE FUNCTION, NOT THE CALL SITE: `publish_latest` is extracted from the shipped script
# (the repo's own idiom — see ci_runner_pool.test.sh:415) because only ONE launcher ever reaches the real
# call site, which is the whole reason this arm exists. A mutation that changed the ARGUMENT ORDER at
# rail-run.sh:1096 while leaving the temp name alone is outside what this arm can see.
PUB_REAL_MV="$(command -v mv)"
PUB_FN="$T/publish-latest.fn"
sed -n '/^publish_latest() {/,/^}/p' "$RR" > "$PUB_FN"
cat > "$T/publish-writer.sh" <<'SH'
#!/usr/bin/env bash
set -uo pipefail
. "$1"
publish_latest "$2" "$3"
SH
mkdir -p "$T/bin-pubrace"
# Quoted heredoc: the comment below names backticked words, and an UNQUOTED heredoc would COMMAND-
# SUBSTITUTE them (measured: `line 637: latest: command not found` on every run — noise, and an executed
# binary if one were ever on PATH). Every expansion this shim needs is passed in a variable instead.
cat > "$T/bin-pubrace/mv" <<'SHIM'
#!/usr/bin/env bash
# Only the `latest` rename is instrumented; every other move is passed straight through.
case "$*" in *"/latest")
  case "${PW:-}" in
    1) : > "$PUB_BARRIER/w1-arrived"
       i=0
       while [ ! -e "$PUB_BARRIER/w2-moved" ] && [ "$i" -lt 400 ]; do sleep 0.01; i=$((i+1)); done ;;
    2) i=0
       while [ ! -e "$PUB_BARRIER/w1-arrived" ] && [ "$i" -lt 400 ]; do sleep 0.01; i=$((i+1)); done
       "$PUB_REAL_MV" "$@"; rc=$?; : > "$PUB_BARRIER/w2-moved"; exit $rc ;;
  esac ;;
esac
exec "$PUB_REAL_MV" "$@"
SHIM
chmod +x "$T/bin-pubrace/mv" "$T/publish-writer.sh"
PR_LOST=0; PR_ITERS=0; PR_LATEST=""
for it in 1 2 3; do
  PR_DIR="$T/pubrace-$it"; PR_BAR="$T/pubrace-bar-$it"
  rm -rf "$PR_DIR" "$PR_BAR"; mkdir -p "$PR_DIR" "$PR_BAR"
  ( PATH="$T/bin-pubrace:$PATH" PW=1 PUB_BARRIER="$PR_BAR" PUB_REAL_MV="$PUB_REAL_MV" "$BASH_BIN" "$T/publish-writer.sh" "$PUB_FN" "$PR_DIR" "rid-a" ; echo $? > "$PR_DIR/w1.rc" ) &
  P1=$!
  ( PATH="$T/bin-pubrace:$PATH" PW=2 PUB_BARRIER="$PR_BAR" PUB_REAL_MV="$PUB_REAL_MV" "$BASH_BIN" "$T/publish-writer.sh" "$PUB_FN" "$PR_DIR" "rid-b" ; echo $? > "$PR_DIR/w2.rc" ) &
  P2=$!
  wait "$P1" "$P2" 2>/dev/null || true
  PR_ITERS=$((PR_ITERS + 1))
  R1="$(cat "$PR_DIR/w1.rc" 2>/dev/null || echo x)"; R2="$(cat "$PR_DIR/w2.rc" 2>/dev/null || echo x)"
  if [ "$R1" != 0 ] || [ "$R2" != 0 ]; then PR_LOST=1; PR_LAST="it=$it w1.rc=$R1 w2.rc=$R2"; fi
  PR_LATEST="$(cat "$PR_DIR/latest" 2>/dev/null || true)"
done
if [ "$PR_ITERS" = 3 ] && [ "$PR_LOST" = 0 ]; then
  ok 'PUBLISH-RACE: two writers on ONE state dir BOTH publish (no writer lost its rename)'
else bad "PUBLISH-RACE: a writer LOST its \`latest\` rename against a concurrent writer (${PR_LAST:-no verdict}) — the temp path is not unique to its writer"
fi
case "$PR_LATEST" in rid-a|rid-b) ok "PUBLISH-RACE: and \`latest\` survived naming a published run ($PR_LATEST)" ;;
  *) bad "PUBLISH-RACE: \`latest\` names no published run (got '$PR_LATEST')" ;; esac
# …and the unique temp leaves NO residue: a shared one could only have been left behind by the loser.
if [ -z "$(ls -A "$T/pubrace-3" 2>/dev/null | grep -E '^\.latest\.tmp' || true)" ]; then
  ok 'PUBLISH-RACE: the temp is cleaned up — no `.latest.tmp*` is left in the state dir'
else bad 'PUBLISH-RACE: a `.latest.tmp*` file was left behind in the state dir'; fi

# ── READBACK: a claim whose pid does NOT read back is refused, and NO rail is spawned ──────────────
# ⛔ THE WRITE-BACK IS NOT THE MEASUREMENT — THE READ-BACK IS. Each of the three writes into the claim can
# fail silently, and the failure the STEAL makes reachable is the nastiest: a launcher that renamed a claim
# aside and then RESTORED it moves the directory under the new owner, so that owner's write lands on a path
# that does not exist for those microseconds. It would then hold NO claim while believing it held one, and
# launch a rail no guard covers — the two-rails hazard the whole block exists to close. So the pid must be
# read back before anything is launched on it, and the refusal must spawn nothing.
# This arm makes the WRITE fail the way a lost write does: the claim's `pid` is a DIRECTORY, so the
# launcher's `printf > $CLAIM/pid` fails and the read-back answers nothing. The guard is graded, not the
# filesystem — under a deleted guard the start proceeds (rc=0) and spawns, which is what the arm reds.
REAL_MKDIR="$(command -v mkdir)"
mkdir -p "$T/bin-readback"
# Quoted heredoc, same reason as the PUBLISH-RACE shim: the comment names a backticked word, and an
# unquoted heredoc would run it as a command on every suite run. `$REAL_MKDIR` is passed in a variable.
cat > "$T/bin-readback/mkdir" <<'SHIM'
#!/usr/bin/env bash
# Only the CLAIM's own mkdir is instrumented: it succeeds, and then a DIRECTORY is planted at `pid` —
# exactly the state a launcher sees when its pid write was lost. Every other mkdir passes straight through.
case "$1" in
  *"/.starting") "$REAL_MKDIR" "$@" || exit $?; "$REAL_MKDIR" -p "$1/pid" 2>/dev/null; exit 0 ;;
esac
exec "$REAL_MKDIR" "$@"
SHIM
chmod +x "$T/bin-readback/mkdir"
n_before="$(rail_invocations 195)"
OUT="$(PATH="$T/bin-readback:$PATH" REAL_MKDIR="$REAL_MKDIR" FAKE_RAIL_SLEEP=1 call start 195)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" 'READBACK: a claim whose pid does not read back REFUSES the start (exit 3)'
assert_contains "$TXT" "could NOT read its own pid back" 'READBACK: and names the failed read-back'
assert_contains "$TXT" "a second start could then launch a second rail" 'READBACK: and says why that is fatal'
if [ "$(rail_invocations 195)" = "$n_before" ]; then ok 'READBACK: NO rail was spawned on a claim nothing could verify'
else bad 'READBACK: a rail was spawned while its claim was unverified'; fi
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-195"

# ── TR-RELEASE: the EXIT trap's own pid read is a BUILTIN, so a failing fork cannot leak the claim ──
# ⛔ `release_claim` decided whether the claim was its own by reading `$CLAIM/pid` through
# `file_or_empty` — a `tr` FORK. On the starvation this whole file models, that fork answers EMPTY, the
# pid then does not compare equal to `$$`, and a refused launch LEAVES ITS CLAIM BEHIND: the residue the
# trap exists to prevent, produced by the failure mode the trap is meant to survive. (Measured, review
# round 4: with a `tr` failing on that read the claim survived the trap, and the suite stayed green — the
# gap this arm closes.) The read is now the builtin `read`, so the release needs no child at all.
# `file_or_empty` is the only caller that spells `tr -d '\r\n'`, and the second argument is that
# FOUR-CHARACTER literal (tr interprets the escapes itself — it is not a CR/LF byte pair), which is why
# the guard below compares against the literal spelling rather than against a printf expansion: an
# earlier revision compared to `$(printf '\r')` (a single CR byte), never matched, and left this arm
# passing while injecting NOTHING (measured, review round 4 — the arm could not fail).
REAL_TR="$(command -v tr)"
mkdir -p "$T/bin-badtr"
cat > "$T/bin-badtr/tr" <<SHIM
#!/usr/bin/env bash
if [ "\${1:-}" = "-d" ] && [ "\${2:-}" = '\\r\\n' ]; then
  printf 'tr: fork: Resource temporarily unavailable\\n' >&2; exit 1
fi
exec "$REAL_TR" "\$@"
SHIM
chmod +x "$T/bin-badtr/tr"
OUT="$(PATH="$T/bin-badtr:$T/bin-badmv:$PATH" FAKE_RAIL_SLEEP=1 call start 183)"; RC="${OUT%%|*}"
assert_rc 5 "$RC" "TR-RELEASE: a refused launch still exits 5 when every forked FILE read fails"
if [ -d "$RAIL_RUN_DIR/fake-repo/pr-183/.starting" ]; then
  bad "TR-RELEASE: the claim SURVIVED the EXIT trap because its pid read forked — a failed read must not keep a dead launcher's claim alive"
else
  ok "TR-RELEASE: the claim was released even with every forked file read failing (the release reads the pid with a builtin)"
fi

# ── TR-RAIL: the RECORDER's read of the rail's own path is a builtin too ─────────────────────────────
# ⛔ THE READ THAT DECIDES WHETHER THE RAIL RUNS AT ALL. `__exec` read `$rd/rail` through `file_or_empty` —
# a `tr` fork — so on a box whose forks are failing it answered EMPTY, logged "the rail vanished:" and then
# `exec bash ""` failed with rc=127, while `start` had already printed `started` and exited 0. The caller
# was told a run had begun and NOTHING ever ran a rail: a false success on the one value that decides
# whether any merging happens (measured, review round 8; `origin/main` has the same shape). Same defect
# class as the claim's own reads, one level down. The `bin-badtr` shim from TR-RELEASE above is reused, so
# the ONLY injected failure is a forked FILE read.
n_before="$(rail_invocations 185)"
OUT="$(PATH="$T/bin-badtr:$PATH" FAKE_RAIL_SLEEP=1 call start 185)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "TR-RAIL: the launch still starts under a failing forked file read"
i=0
while [ "$i" -lt 200 ]; do
  [ "$(rail_invocations 185)" -gt "$n_before" ] && break
  sleep 0.05; i=$((i + 1))
done
if [ "$(rail_invocations 185)" -gt "$n_before" ]; then
  ok "TR-RAIL: and a rail was ACTUALLY spawned — the recorder read its path without a fork"
else
  bad "TR-RAIL: NO rail was spawned although start reported success — the recorder's read of the rail path answered empty and it exec'd an empty path"
fi
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-185/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── MISMATCH: when the claim changes under the start, the refusal NAMES THAT CAUSE ──────────────────
# ⛔ AN EXIT-3 LINE MUST NOT BLAME A SECOND LAUNCHER THAT DOES NOT EXIST. The re-read above re-enters the
# claim loop on a mismatch, so that loop's SECOND `mkdir` failure used to print "held by another start" —
# and point at a `status` poll that resolves `no-run` — even with NOBODY else running. Measured, review
# round 8: a lone `start` against an abandoned claim that had written `created`, with a `tr` failing on
# that read, printed exactly that, while removing the claim by hand was the real remedy and was not
# printed. The shape below is deterministic (no concurrency): the `tr`-backed judgement sees no `created`
# and judges the claim on its mtime; the builtin re-read sees the real `created`; the fingerprints differ.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-186/.starting"
printf '%s\n' "$(( $(date +%s) - 600 ))" > "$RAIL_RUN_DIR/fake-repo/pr-186/.starting/created"
# make the DIRECTORY old too, so the mtime fallback agrees with the abandoned `created`
touch -t 200001010000 "$RAIL_RUN_DIR/fake-repo/pr-186/.starting" 2>/dev/null || true
OUT="$(PATH="$T/bin-badtr:$PATH" call start 186)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "MISMATCH: a claim that changed under the start refuses the start (exit 3)"
assert_contains "$TXT" "NOT the abandoned one this start judged" "MISMATCH: and names the real cause instead of a second launcher"
assert_not_contains "$TXT" "held by another start" "MISMATCH: never blames a second start that may not exist"
assert_contains "$TXT" "rm -rf $RAIL_RUN_DIR/fake-repo/pr-186/.starting" "MISMATCH: and prints the removal that IS the remedy"
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-186"

# ── UNMOVABLE: a claim that CANNOT be moved aside names the file system, not a second launcher ────────
# ⛔ THE OTHER PATH TO THE SAME WRONG MESSAGE. `mv` can fail for reasons that have nothing to do with
# another start: an unwritable run-state dir, a full or read-only file system, every per-launcher steal
# name taken. The loop then reaches its second `mkdir` failure with NOBODY else running and used to print
# "held by another start" — pointing at a launcher that does not exist, and withholding the removal that
# IS the remedy. Measured, review round 9 (a claim in a `chmod 555` PR dir, and separately with all 50
# steal names occupied): same wrong line, rc=3, `status` resolving `no-run`. The move's OWN error is now
# carried into the refusal, so the file system's words are what the reader gets.
mkdir -p "$T/bin-claimmv"
cat > "$T/bin-claimmv/mv" <<SHIM
#!/usr/bin/env bash
case "\$1" in *"/.starting") printf 'mv: cannot move the claim: Read-only file system\n' >&2; exit 1 ;; esac
exec "$REAL_MV" "\$@"
SHIM
chmod +x "$T/bin-claimmv/mv"
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-187/.starting"
printf '%s\n' "$(( $(date +%s) - 600 ))" > "$RAIL_RUN_DIR/fake-repo/pr-187/.starting/created"
OUT="$(PATH="$T/bin-claimmv:$PATH" call start 187)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "UNMOVABLE: a claim that cannot be moved aside refuses the start (exit 3)"
assert_contains "$TXT" "could NOT move the abandoned claim" "UNMOVABLE: and says the claim could not be moved aside"
assert_contains "$TXT" "Read-only file system" "UNMOVABLE: passing the file system's OWN words through"
assert_not_contains "$TXT" "held by another start" "UNMOVABLE: never blames a second start that does not exist"
assert_contains "$TXT" "rm -rf $RAIL_RUN_DIR/fake-repo/pr-187/.starting" "UNMOVABLE: and still prints the removal that IS the remedy"
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-187"

# ── NONAME: the SAME refusal when there is no `mv` to report from at all ─────────────────────────────
# ⛔ THE BRANCH IS KEYED ON THE OUTCOME, NOT ON `mv`'s TEXT. With every per-launcher steal name occupied
# there is no `mv` at all, so `mv`'s stderr is empty — and the silent-`mv` case looks identical. Round 9
# keyed the refusal on that text and these two fell through to "held by another start" (measured, review
# round 10: nobody else running, claim present, rc=3, remedy withheld). `c_move_failed` is set whenever
# the claim is still there and was not cleared, so this arm and the silent-`mv` case share one branch.
# The wrapper pre-creates the 50 names for ITS OWN `$$` and `exec`s the script, so the pid the script sees
# is the one whose names are taken.
cat > "$T/wrap-stealnames.sh" <<WRAP
#!/usr/bin/env bash
n=0
while [ "\$n" -lt 50 ]; do mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-188/.starting.stale.\$\$.\$n"; n=\$((n + 1)); done
exec "$BASH_BIN" "$RR" "\$@"
WRAP
chmod +x "$T/wrap-stealnames.sh"
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-188/.starting"
printf '%s\n' "$(($(date +%s) - 600))" > "$RAIL_RUN_DIR/fake-repo/pr-188/.starting/created"
OUT="$("$T/wrap-stealnames.sh" start 188 2>&1)"; RC=$?
assert_rc 3 "$RC" "NONAME: no free steal name still refuses the start (exit 3)"
assert_contains "$OUT" "could NOT move the abandoned claim" "NONAME: and names the claim it could not clear"
assert_contains "$OUT" "reported no reason" "NONAME: saying only that no reason was reported"
assert_not_contains "$OUT" "held by another start" "NONAME: never blames a second start that does not exist"
assert_contains "$OUT" "rm -rf $RAIL_RUN_DIR/fake-repo/pr-188/.starting" "NONAME: and still prints the removal that IS the remedy"
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-188" "$T/wrap-stealnames.sh"

# ── NOCLAIM: a `mkdir` that failed with NOTHING at the path is an ENVIRONMENT error, not a claim ─────
# ⛔ EVERY BRANCH BELOW ASSUMED A CLAIM WAS THERE. `mkdir` fails with EEXIST (a claim to judge) and with
# EACCES/EROFS/ENOSPC/ENOTDIR (no claim at all) under the same status. Measured, review round 11: with the
# run-state dir unwritable and nothing at `.starting`, `start` printed "CANNOT TELL whether the claim … is
# live" and offered `rm -rf` for a path that did not exist, while the real cause (it could not create the
# claim) was never named — at exit 3, though the doc reserves 2 for an environment error named in its
# line. A dangling symlink reproduces the shape portably and even as root: `mkdir` fails, `-e` is false.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-190"
ln -sfn /nonexistent-claim-target "$RAIL_RUN_DIR/fake-repo/pr-190/.starting"
OUT="$(call start 190)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" "NOCLAIM: an uncreatable claim path is an environment error (exit 2)"
assert_contains "$TXT" "could NOT create the claim" "NOCLAIM: and names the step that failed, not a claim"
assert_contains "$TXT" "mkdir:" "NOCLAIM: carrying mkdir's own words"
assert_not_contains "$TXT" "has just begun" "NOCLAIM: never reports an absent path as a claim someone just made"
assert_not_contains "$TXT" "rm -rf" "NOCLAIM: and never offers to remove a path that does not exist"
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-190"

# ── SILENTMV: a `mv` that exits 0 and moves NOTHING is a failed move, not a race ─────────────────────
# ⛔ THE THIRD WAY INTO THE SAME BRANCH, FROM THE OTHER SIDE. When the rename reports success without moving
# the claim, the post-rename verify reads an EMPTY fingerprint from a path that was never created and
# reported a RACE — with nobody else running, and no removal offered although the claim was still sitting
# there (measured, review round 11). Reclassified as the failed move it is, which is also what makes the
# "`mv` failed silently" cause in the refusal text reachable rather than aspirational.
mkdir -p "$T/bin-silentmv"
cat > "$T/bin-silentmv/mv" <<SHIM
#!/usr/bin/env bash
case "\$1" in *"/.starting") exit 0 ;; esac
exec "$REAL_MV" "\$@"
SHIM
chmod +x "$T/bin-silentmv/mv"
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-191/.starting"
printf '%s\n' "$(( $(date +%s) - 600 ))" > "$RAIL_RUN_DIR/fake-repo/pr-191/.starting/created"
OUT="$(PATH="$T/bin-silentmv:$PATH" call start 191)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "SILENTMV: a rename that moved nothing refuses the start (exit 3)"
assert_contains "$TXT" "could NOT move the abandoned claim" "SILENTMV: as a FAILED MOVE, not as a race"
assert_not_contains "$TXT" "raced another start" "SILENTMV: never reports a race nothing raced"
assert_contains "$TXT" "reported no reason" "SILENTMV: and says only that no reason was reported"
assert_contains "$TXT" "rm -rf $RAIL_RUN_DIR/fake-repo/pr-191/.starting" "SILENTMV: and prints the removal that IS the remedy"
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-191"

# ── MISMATCH-LIVE: the claim that replaced the judged one is JUDGED before anything is offered ─────
# ⛔ THE MISMATCH BRANCH IS REACHED WITHOUT THE AGE/PROBE JUDGEMENT EVER RUNNING. `c_mismatch` is set by the
# re-read and `continue`s, and `tries` is already past 1, so the loop's own judgement block is unreachable —
# the only fact known about the claim now present is that it is NOT the abandoned node this start measured.
# The likeliest such node is a RIVAL'S FRESH CLAIM, and the refusal used to hand out `rm -rf` for it with no
# evidence printed at all (measured, review round 11: a claim holding a LIVE pid and `created`=now got
# "remove it and retry:  rm -rf …"). The shim swaps a live claim in at the `mv`, which is what a winner
# does; nothing here is racy.
sleep 60 & SPID=$!
mkdir -p "$T/bin-swap"
cat > "$T/bin-swap/mv" <<SHIM
#!/usr/bin/env bash
case "\$1" in
  *"/.starting")
    rm -rf "\$1" && mkdir -p "\$1" || exit 1
    printf '%s\n' "$SPID" > "\$1/pid"
    printf '%s\n' "$(date +%s)" > "\$1/created"
    printf 'mv: simulated swap\n' >&2; exit 1 ;;
esac
exec "$REAL_MV" "\$@"
SHIM
chmod +x "$T/bin-swap/mv"
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-192/.starting"
printf '%s\n' "$(( $(date +%s) - 600 ))" > "$RAIL_RUN_DIR/fake-repo/pr-192/.starting/created"
touch -t 200001010000 "$RAIL_RUN_DIR/fake-repo/pr-192/.starting" 2>/dev/null || true
OUT="$(PATH="$T/bin-swap:$PATH" call start 192)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
kill "$SPID" 2>/dev/null || true
assert_rc 3 "$RC" "MISMATCH-LIVE: a claim that changed under the start refuses the start (exit 3)"
assert_contains "$TXT" "NOT the abandoned one this start judged" "MISMATCH-LIVE: and names the real cause"
assert_contains "$TXT" "pid=$SPID" "MISMATCH-LIVE: printing the pid of the claim that is actually there"
assert_contains "$TXT" "(since created)" "MISMATCH-LIVE: the shown age is derived from created, not from the mtime"
assert_contains "$TXT" "NO removal is offered" "MISMATCH-LIVE: withholding the removal for a claim it did not judge"
assert_not_contains "$TXT" "rm -rf $RAIL_RUN_DIR/fake-repo/pr-192/.starting" "MISMATCH-LIVE: so no delete command is printed for a live rival claim"
rm -rf "$RAIL_RUN_DIR/fake-repo/pr-192" "$T/bin-swap" "$T/bin-silentmv"

# ── C: refused — the rail's own words and its own exit status ────────────────
OUT="$(FAKE_RAIL_REFUSAL='python shards 3 of 8 failed' FAKE_RAIL_RC=1 call start 102)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "REFUSED: start exits 0 (the launch started; the verdict comes from status)"
OUT="$(GH_MODE=open wait_state refused 102)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 20 "$RC" "REFUSED: exit code 20"
assert_state "$TXT" refused "REFUSED: the state word is 'refused'"
assert_contains "$TXT" "python shards 3 of 8 failed" "REFUSED: quotes the rail's own refusal line"
assert_not_contains "$TXT" "landed" "REFUSED: never reported as landed"

# ── C2: rc=1 with NO refusal line is an ERROR, not a verdict about the head ──
# admin-merge.sh also exits 1 when it could not READ what it needed (an unreadable head/draft probe, a
# missing parser, a failed cd). Claiming "refused this head" there sends a lane hunting a code defect
# that was never analysed.
FAKE_RAIL_RC=1 call start 121 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 121)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" 'ERROR-RC: rc=1 with no `admin-merge: ✗` line ABSTAINS (25)'
assert_state "$TXT" unknown "ERROR-RC: the state word is 'unknown', not 'refused'"
assert_not_contains "$TXT" "it refused this head" "ERROR-RC: never claims a refusal it cannot show"

# ── D: killed — the rail died of a SIGNAL, which is neither a refusal nor a landing
FAKE_RAIL_PIDFILE="$T/rail-pid.txt" FAKE_RAIL_SLEEP=30 call start 103 >/dev/null
RD103="$(rundir 103 "$(cat "$RAIL_RUN_DIR/fake-repo/pr-103/latest")")"
PIDS+=("$(cat "$RD103/pid" 2>/dev/null || true)")
i=0; while [ ! -s "$T/rail-pid.txt" ] && [ "$i" -lt 80 ]; do sleep 0.1; i=$((i + 1)); done
RAILPID="$(cat "$T/rail-pid.txt" 2>/dev/null || true)"
PIDS+=("$RAILPID")
if [ -n "$RAILPID" ]; then kill -TERM "$RAILPID" 2>/dev/null; else bad "KILLED: the fake rail never recorded a pid"; fi
OUT="$(GH_MODE=open wait_state killed 103)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 21 "$RC" "KILLED: exit code 21"
assert_contains "$TXT" "SIGTERM" "KILLED: names the signal that ended it"
assert_not_contains "$TXT" "landed" "KILLED: never reported as landed"

# ── D2/D3: a SIGNAL DEATH with an unreadable PR state is NOT a verdict ───────
# `killed` is a claim about the rail; landing is a claim about the PR. If the artifact cannot be read
# the second is unknown, and asserting `killed` over a possibly-merged PR is the wrong direction.
OUT="$(craft 131 dead-rail rc=143)"; RAILDIR="$OUT"
OUT="$(GH_MODE=fail poll 131)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "KILL+UNREAD: rc=143 with an unreadable PR state ABSTAINS (25)"
assert_not_contains "$TXT" "killed" "KILL+UNREAD: never claims a kill verdict over an unread artifact"
OUT="$(craft 132 dead-err rc=1)"; 
OUT="$(GH_MODE=fail poll 132)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "REFUSE+UNREAD: rc=1 with an unreadable PR state ABSTAINS (25)"
assert_not_contains "$TXT" "refused" "REFUSE+UNREAD: never claims a refusal over an unread artifact"

# ── D4: rc≠0 + MERGED — the artifact outranks a written non-zero status ─────
craft 133 merged-nonzero rc=1 >/dev/null
OUT="$(GH_MODE=merged poll 133)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 0 "$RC" "NONZERO+MERGED: exit code 0 (the PR is merged)"
assert_contains "$TXT" "verdict=artifact" "NONZERO+MERGED: attributed to the artifact, not to a rail success"

# ── E: landed — the rail's OWN verdict (rc=0 AND the artifact agree) ─────────
OUT="$(GH_MODE=merged call start 104)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "LANDED: start exits 0"
OUT="$(GH_MODE=merged wait_state landed 104)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 0 "$RC" "LANDED: exit code 0"
assert_contains "$TXT" "verdict=rail" "LANDED: counted as the RAIL's verdict (rc=0 and the artifact agree)"

# ── F: rc=0 is NOT a landing — the artifact has to agree ────────────────────
OUT="$(GH_MODE=open call start 105)"; RC="${OUT%%|*}"
OUT="$(GH_MODE=open wait_state exited-zero 105)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 23 "$RC" "EXITED-ZERO: exit code 23"
assert_state "$TXT" exited-zero "EXITED-ZERO: rc=0 with an UNMERGED PR is not a landing"
assert_not_contains "$TXT" "landed" "EXITED-ZERO: never reported as landed"

# ── G: rc=0 + an UNREADABLE PR state abstains instead of claiming a landing ─
GH_MODE=fail call start 106 >/dev/null
OUT="$(GH_MODE=fail wait_state unknown 106)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "UNKNOWN: exit code 25"
assert_not_contains "$TXT" "verdict=rail" "UNKNOWN: an unread artifact is NOT a rail verdict"
assert_not_contains "$TXT" "verdict=artifact" "UNKNOWN: an unread artifact is NOT an artifact verdict"
assert_not_contains "$TXT" "it refused this head" "UNKNOWN: an unread artifact is NOT a refusal"

# ── H: the RECORDER dies, the RAIL lives → still `running` ──────────────────
# #2885's inversion: a SIGKILLed recorder writes nothing while the rail keeps running AND can still
# merge. "The recorder is gone" must never be read as "nothing is running".
FAKE_RAIL_PIDFILE="$T/rail-pid2.txt" FAKE_RAIL_SLEEP=30 call start 107 >/dev/null
RD107="$(rundir 107 "$(cat "$RAIL_RUN_DIR/fake-repo/pr-107/latest")")"
REC="$(cat "$RD107/pid" 2>/dev/null || true)"
PIDS+=("$REC" "$(cat "$T/rail-pid2.txt" 2>/dev/null || true)")
if [ -n "$REC" ]; then kill -9 "$REC" 2>/dev/null; fi
OUT="$(GH_MODE=open wait_state running 107)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 10 "$RC" "RECORDER-GONE: the RAIL is still alive, so the run is STILL RUNNING (10)"
assert_contains "$TXT" "RAIL is still running" "RECORDER-GONE: says the RAIL is what is still alive"

# ── H2: BOTH gone, no exit status → gone-without-verdict (the missing state) ─
if [ -s "$T/rail-pid2.txt" ]; then kill -9 "$(cat "$T/rail-pid2.txt")" 2>/dev/null; fi
OUT="$(GH_MODE=open wait_state gone-without-verdict 107)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 22 "$RC" "GONE: exit code 22"
assert_state "$TXT" gone-without-verdict "GONE: no exit status + recorder and rail gone is its OWN state"
assert_not_contains "$TXT" "landed" "GONE: never reported as landed"
assert_contains "$TXT" "NO VERDICT" "GONE: says plainly that this run produced no verdict"

# ── H1b: BOTH gone but the artifact UNREADABLE → unknown, never a terminal no-verdict ─
# `gone-without-verdict` is a terminal claim about the run, so it needs the artifact read to have
# succeeded. A poller branching on 22 must not record "no verdict" for a head it could not read.
OUT="$(GH_MODE=fail wait_state unknown 107)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "GONE+UNREAD: no exit status, nothing alive, artifact unread → unknown (25)"
assert_contains "$TXT" "artifact=unread" "GONE+UNREAD: says the artifact read abstained"
assert_not_contains "$TXT" "gone-without-verdict" "GONE+UNREAD: never a terminal no-verdict claim"

# ── H3: the same gone run, PR MERGED → landed=artifact ─────────────────────
# The artifact outranks the exit status: reporting 'gone' over a real merge is the wrong direction.
OUT="$(GH_MODE=merged poll 107)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 0 "$RC" "GONE+MERGED: exit code 0"
assert_contains "$TXT" "verdict=artifact" "GONE+MERGED: attributed to the ARTIFACT, not to this run"
assert_contains "$TXT" "no rail verdict" "GONE+MERGED: still says this run produced no rail verdict"

# ── R: THE IDENTITY OF THE ARTIFACT READ ──────────────────────────────────
# `gh pr view <N>` resolves a bare number against ambient GH_REPO or the caller's cwd, so a merged PR
# with the SAME NUMBER in ANOTHER repo can read as this one's landing. That is terminal news: it stops
# a lane driving a PR that is not merged. The read must name the repo AND the PR.
craft 150 wrongid rc=0 >/dev/null
OUT="$(GH_MODE=wrongrepo poll 150)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "IDENTITY: a MERGED read whose url names ANOTHER repo is not a landing"
assert_state "$TXT" unknown "IDENTITY: it abstains instead"
assert_contains "$TXT" "artifact=unread" "IDENTITY: and says the artifact read abstained"
# and the same run reads `landed` once the URL names this PR — the check discriminates, not the mode
OUT="$(GH_MODE=merged poll 150)"; assert_rc 0 "${OUT%%|*}" "IDENTITY: the SAME run reads landed when the url names this repo+PR"
# …and with NO identity ANYWHERE (no pin, no origin, no record) the read abstains: it cannot know
# which repo the number belongs to, and guessing is what produces a false `landed`.
# ⛔ THE ARM MUST DISCRIMINATE. Asserting only `no-run` passes for ANY key, including the single
# constant the old code hashed every non-git cwd to (`nogit`) — so TWO different directories are
# polled and the KEYS are compared: a per-directory hash gives two different `repo-…` keys.
mkdir -p "$T/scratch-id" "$T/scratch-id2"
ID_OUT="$(cd "$T/scratch-id" && RAIL_RUN_REPO_SLUG= "$BASH_BIN" "$RR" status 501 2>&1)"
ID_OUT2="$(cd "$T/scratch-id2" && RAIL_RUN_REPO_SLUG= "$BASH_BIN" "$RR" status 501 2>&1)"
assert_contains "$ID_OUT" "no-run" "IDENTITY: with no resolvable identity the key is a per-directory hash"
ID_KEY1="$(field "$ID_OUT" repo)"; ID_KEY2="$(field "$ID_OUT2" repo)"
case "$ID_KEY1" in repo-*) ok "IDENTITY: the key is a HASH, not a constant" ;; *) bad "IDENTITY: key='$ID_KEY1' (want repo-<hash>)" ;; esac
if [ -n "$ID_KEY1" ] && [ "$ID_KEY1" != "$ID_KEY2" ]; then ok "IDENTITY: two directories never share one key"
else bad "IDENTITY: both directories keyed '$ID_KEY1' — one constant for many repos"; fi

# ── S: a `✗` line can be a READ FAILURE, which is not a verdict about the head ──
cat > "$T/bin/rail-unreadable" <<'UNR'
#!/usr/bin/env bash
printf 'admin-merge: ✗ BLOCK [head_unreadable] [rate_limited] — could not READ the head of PR #152\n'
exit 1
UNR
chmod +x "$T/bin/rail-unreadable"
# ⛔ THE FIXTURE IS WRITTEN BEFORE THE START THAT NEEDS IT. This start used to run against a rail that
# did not exist yet, so it died "no rail at …" with its output discarded and nothing ever exercised
# PR 152 — a dead arm that read like coverage.
START_152="$(RAIL_RUN_RAIL="$T/bin/rail-unreadable" call start 152)"; RC="${START_152%%|*}"
assert_rc 0 "$RC" "READ-FAILURE: a run starts against a rail whose head read fails"
assert_contains "${START_152#*|}" "started pr=152" "READ-FAILURE: and it records a run for that PR"
START_OUT="$(RAIL_RUN_RAIL="$T/bin/rail-unreadable" call start 153)"; RC="${START_OUT%%|*}"
assert_rc 0 "$RC" "READ-FAILURE: the run starts against a rail that will fail to read"
# GH_MODE=open: with a MERGED artifact the merge wins over ANY rail failure, so the ✗ line only
# decides when the artifact is not already a landing.
OUT="$(GH_MODE=open wait_state unknown 153)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "READ-FAILURE: a ✗ BLOCK [head_unreadable] is NOT a refusal of this head"
assert_state "$TXT" unknown "READ-FAILURE: it abstains"
assert_contains "$TXT" "did not judge your change" "READ-FAILURE: and says the run never judged the change"
assert_not_contains "$TXT" "refused this head" "READ-FAILURE: never claims a refusal"

# ── T: the run-record bound — an abstaining record cannot block the PR forever ──
craft 154 oldfence pid=$$ start=0 >/dev/null
OUT="$(call start 154)"; assert_rc 3 "${OUT%%|*}" "RECORD: an abstaining (off-fence) record blocks a young start"
touch -t 202001010000 "$(rundir 154 oldfence)"
OUT="$(FAKE_RAIL_SLEEP=6 call start 154)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "RECORD: the same record past RAIL_RUN_RECORD_MAX does NOT block — no PR is un-startable forever"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-154/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── U: a recorder that abstains, with a RAIL that is provably alive → running ──
FAKE_RAIL_PIDFILE="$T/rail-pid3.txt" FAKE_RAIL_SLEEP=20 call start 155 >/dev/null
RD155="$(rundir 155 "$(cat "$RAIL_RUN_DIR/fake-repo/pr-155/latest")")"
printf '%s\n' "$$" > "$RD155/pid"; printf '0\n' > "$RD155/start"     # recorder fence unusable
PIDS+=("$(cat "$T/rail-pid3.txt" 2>/dev/null || true)")
OUT="$(wait_state running 155)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 10 "$RC" "RAIL-ALIVE: the recorder abstains but the RAIL is alive → running (10)"
assert_contains "$TXT" "recorder=abstained" "RAIL-ALIVE: says which incarnation carried the evidence"

# ── V: one PR, one key — the two documented spellings converge ───────────────
FAKE_RAIL_SLEEP=8 call start 156 --repo fake/repo >/dev/null
OUT="$(poll 156)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 10 "$RC" "CONVERGE: a poll WITHOUT --repo finds the run started WITH it (one key per repo)"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-156/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── W: no git, no pin — the fallback key is per-DIRECTORY, not one constant ──
mkdir -p "$T/scratch-a" "$T/scratch-b"
KEY_A="$(cd "$T/scratch-a" && RAIL_RUN_REPO_SLUG= "$BASH_BIN" "$RR" status 500 2>&1 | sed -n 's/.*repo=\([^ ]*\).*/\1/p')"
KEY_B="$(cd "$T/scratch-b" && RAIL_RUN_REPO_SLUG= "$BASH_BIN" "$RR" status 500 2>&1 | sed -n 's/.*repo=\([^ ]*\).*/\1/p')"
if [ -n "$KEY_A" ] && [ "$KEY_A" != "$KEY_B" ]; then
  ok "NOGIT: two non-git directories get DIFFERENT keys ($KEY_A vs $KEY_B)"
else bad "NOGIT: the fallback key is shared ($KEY_A vs $KEY_B) — one scratch run could be read as another's"; fi

# ── I: the incarnation fence — a LIVE pid alone is not "running" ────────────
# A reused pid (or a record with no usable start) must never read as running: 'running' is a claim
# about THIS run, not about a number. A MERGED artifact still wins over the abstention.
craft 108 fence pid="$$" start=0 >/dev/null
OUT="$(GH_MODE=open poll 108)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "FENCE: a live pid with an unusable incarnation ABSTAINS (25)"
assert_not_contains "$TXT" "running" "FENCE: a live pid alone never reads as running"
craft 118 fence-merged pid="$$" start=0 >/dev/null
OUT="$(GH_MODE=merged poll 118)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 0 "$RC" "FENCE+MERGED: the ARTIFACT wins over the liveness abstention (0)"
assert_contains "$TXT" "verdict=artifact" "FENCE+MERGED: attributed to the artifact"

# ── I2: no incarnation recorded at all → abstention, NOT a death witness ────
craft 119 empty-dir >/dev/null
OUT="$(GH_MODE=open poll 119)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "NO-INCARNATION: an absent record ABSTAINS instead of reading as gone (25)"
assert_not_contains "$TXT" "gone-without-verdict" "NO-INCARNATION: never a death witness"

# ── J: a corrupt exit-status file is not a verdict ──────────────────────────
craft 109 corrupt rc=not-a-number >/dev/null
OUT="$(GH_MODE=open poll 109)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "CORRUPT-RC: exit code 25"
assert_not_contains "$TXT" "landed" "CORRUPT-RC: never read as a landing"

# ── K: no-run is its own state ──────────────────────────────────────────────
OUT="$(poll 999)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 24 "$RC" "NO-RUN: exit code 24"
assert_state "$TXT" no-run "NO-RUN: nothing was ever started for this PR"
OUT="$(poll 999 --run nope)"; assert_rc 24 "${OUT%%|*}" "NO-RUN: an unknown --run id is no-run, not the newest run"

# ── L: --run pins ATTRIBUTION — an old run id never reports the newest run ──
GH_MODE=open FAKE_RAIL_RC=1 FAKE_RAIL_REFUSAL='run A refused' call start 110 >/dev/null
RID_A="$(cat "$RAIL_RUN_DIR/fake-repo/pr-110/latest")"
OUT="$(GH_MODE=open wait_state refused 110 --run "$RID_A")"; assert_rc 20 "${OUT%%|*}" "ATTRIBUTION: run A refuses"
GH_MODE=merged FAKE_RAIL_RC=0 call start 110 >/dev/null
OUT="$(GH_MODE=merged wait_state landed 110)"; assert_rc 0 "${OUT%%|*}" "ATTRIBUTION: run B (the newest) lands"
OUT="$(GH_MODE=open poll 110 --run "$RID_A")"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 20 "$RC" "ATTRIBUTION: polling run A still reports A's refusal"
assert_contains "$TXT" "run=$RID_A" "ATTRIBUTION: and names run A, not the newest run"
OUT="$(GH_MODE=open poll 110 --run="$RID_A")"; assert_rc 20 "${OUT%%|*}" "ATTRIBUTION: the --run=<id> spelling works too"

# ── M: session isolation is MEASURED — 'shared' is named, never assumed away ─
# The rail is made to WAIT, exactly as arm A does: the session word is measured from the RECORDER's
# process group, and a rail that exits instantly takes the recorder with it, so the honest answer is
# `unknown` (an abstention) rather than the `shared` this arm is about. Keep the recorder alive across
# the measurement so the arm discriminates the NO_SETSID path instead of racing process exit.
OUT="$(RAIL_RUN_NO_SETSID=1 FAKE_RAIL_SLEEP=3 call start 111)"; TXT="${OUT#*|}"
assert_contains "$TXT" "session=shared" "ISOLATION: RAIL_RUN_NO_SETSID=1 reports session=shared"
assert_contains "$TXT" "WILL reach it" "ISOLATION: the shared-group residual risk is named, not hidden"
OUT="$(GH_MODE=merged wait_state landed 111)"; assert_rc 0 "${OUT%%|*}" "ISOLATION: a shared-session run is still polled to a verdict"

# ── N: exit 5 — a spawn that dies without recording a pid is SAID, not reported as a run
mkdir -p "$T/badbash"
printf '#!/bin/sh\nexit 3\n' > "$T/badbash/bash"; chmod +x "$T/badbash/bash"
OUT="$(PATH="$T/badbash:$PATH" call start 114)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 5 "$RC" "LAUNCH: a spawn that records no pid exits 5"
assert_contains "$TXT" "no pid was recorded within 5s" "LAUNCH: says the launch FAILED (and calls it a timeout)"
# ⛔ AND IT NAMES THE RUN DIR IT LEAVES BEHIND, with the removal to perform once the log is read. The
# sibling publish-failure path always did that; this one named only the log, so the state a reader is
# left holding had no way out printed anywhere.
assert_contains "$TXT" "its run dir is left as evidence" "LAUNCH: names the run dir it leaves as evidence"
assert_contains "$TXT" "remove it once" "LAUNCH: and the removal to perform (an in-band way out)"
OUT="$(poll 114)"; assert_rc 24 "${OUT%%|*}" "LAUNCH: and nothing is left claiming a live run (the claim was released)"

# ── O: --repo=<slug> inline form keys the state and reaches the rail ────────
OUT="$(FAKE_RAIL_SLEEP=6 call start 115 --no-rerun --repo=acme/widgets)"; TXT="${OUT#*|}"
assert_contains "$TXT" "repo=acme/widgets" "ARGS: the --repo=<slug> form is honoured and echoed"
RAIL_ARGV="$(last_argv)"
# THE RAIL ONLY PARSES THE TWO-TOKEN FORM: given the `=` spelling it forwards the token onward and
# resolves its TARGET from the checkout (measured against the real script), so the record would claim a
# repo the run never touched. The rewrite is what keeps the record and the rail's target the same repo.
if [ "$RAIL_ARGV" = "115 --no-rerun --repo acme/widgets" ]; then
  ok "ARGS: the rail received the PR, its own flags and --repo in order"
else bad "ARGS: the rail received '$RAIL_ARGV'"; fi
if [ -d "$RAIL_RUN_DIR/acme-widgets/pr-115" ]; then ok "ARGS: the run key follows the --repo slug"
else bad "ARGS: no run state under acme-widgets/pr-115"; fi
OUT="$(poll 115 --repo acme/widgets)"; assert_rc 10 "${OUT%%|*}" "ARGS: status finds the run by the SAME slug"
OUT="$(poll 115)"; assert_rc 24 "${OUT%%|*}" "ARGS: without --repo it is a DIFFERENT key (no silent cross-repo read)"

# ── P: the CLAIM window is in flight, not dead ─────────────────────────────
# The claim dir exists for a few instructions before its `pid` is written. Reading that window as
# "no owner" let a second start DELETE a live claim and launch a second rail — the race the claim
# exists to close, re-opened inside the guard.
CLAIMDIR="$RAIL_RUN_DIR/fake-repo/pr-140/.starting"
mkdir -p "$CLAIMDIR"
OUT="$(call start 140)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "CLAIM-WINDOW: a claim with no pid YET refuses the start (in flight)"
assert_contains "$TXT" "has just begun" "CLAIM-WINDOW: says the other start has just begun"
touch -t 202001010000 "$CLAIMDIR"
OUT="$(FAKE_RAIL_SLEEP=6 call start 140)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 0 "$RC" "CLAIM-STALE: a claim older than the bound is cleared and the start proceeds"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-140/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")
# a claim whose recorded pid is ALIVE and off-fence (rc 2) blocks while young, clears when old
CLAIMDIR="$RAIL_RUN_DIR/fake-repo/pr-141/.starting"
mkdir -p "$CLAIMDIR"; printf '%s\n' "$$" > "$CLAIMDIR/pid"; printf '0\n' > "$CLAIMDIR/start"
OUT="$(call start 141)"; assert_rc 3 "${OUT%%|*}" "CLAIM-FENCE: an UNVERIFIABLE young claim blocks"
touch -t 202001010000 "$CLAIMDIR"
OUT="$(FAKE_RAIL_SLEEP=6 call start 141)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "CLAIM-FENCE: an old unverifiable claim cannot block this PR forever"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-141/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")
# a run record that is LIVE but has recorded NO incarnation yet (launch in progress) blocks too
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-142/inflight"
printf '\n' > "$RAIL_RUN_DIR/fake-repo/pr-142/inflight/repo"
: > "$RAIL_RUN_DIR/fake-repo/pr-142/inflight/log"
printf 'inflight\n' > "$RAIL_RUN_DIR/fake-repo/pr-142/latest"
OUT="$(call start 142)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "IN-FLIGHT: a run whose launch has not recorded an incarnation yet blocks a second rail"
assert_contains "$TXT" "may still be alive" "IN-FLIGHT: and says so, rather than reporting no-run"
touch -t 202001010000 "$RAIL_RUN_DIR/fake-repo/pr-142/inflight"
OUT="$(FAKE_RAIL_SLEEP=6 call start 142)"; assert_rc 0 "${OUT%%|*}" "IN-FLIGHT: an abandoned record older than the bound does not block"

# ── AA: `--` stops identity capture, and the identity still reaches the rail exactly once ──────
OUT="$(FAKE_RAIL_SLEEP=6 call start 149 -- --repo=other/thing)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "DD: a --repo= AFTER -- is left for the rail, not taken as the identity"
RD149="$(rundir 149 "$(cat "$RAIL_RUN_DIR/fake-repo/pr-149/latest")")"
if [ "$(rd_field "$RD149" repo)" = "fake/repo" ]; then
  ok "DD: the identity stayed the pinned one (fake/repo), not other/thing"
else bad "DD: the identity became '$(rd_field "$RD149" repo)' — a rail-side --repo leaked into it"; fi
RAIL_ARGV="$(last_argv)"
# The identity is placed BEFORE any `--` (past it the rail refuses `--repo` by name), and the
# rail-side `--repo=other/thing` after it stays untouched.
if [ "$RAIL_ARGV" = "149 --repo fake/repo -- --repo=other/thing" ]; then
  ok "DD: the identity is forwarded BEFORE -- and the rail-side --repo is left alone"
else bad "DD: unexpected rail argv '$RAIL_ARGV' (want '149 --repo fake/repo -- --repo=other/thing')"; fi
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-149/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── AB: the identity is CASE-insensitive, like GitHub's own repo names ─────────────────────────
# `ACME/Widgets` (what a clone URL may spell) must be the SAME run as `acme/widgets`, or `landed` is
# unreachable for ever and a case-sensitive filesystem gets two keys (two rails) for one PR.
OUT="$(FAKE_RAIL_SLEEP=6 call start 170 --repo ACME/Widgets)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "CASE: a mixed-case slug is accepted"
OUT="$(poll 170 --repo acme/widgets)"; RC="${OUT%%|*}"
assert_rc 10 "$RC" "CASE: and the canonical lower-case spelling finds the SAME run"
RD170="$RAIL_RUN_DIR/acme-widgets/pr-170/$(cat "$RAIL_RUN_DIR/acme-widgets/pr-170/latest" 2>/dev/null)"
if [ "$(rd_field "$RD170" repo)" = "acme/widgets" ]; then ok "CASE: the record is lower-cased"
else bad "CASE: the record kept its case ('$(rd_field "$RD170" repo)') — a canonical URL would never match it"; fi
OUT="$(poll 170 --repo ACME/Widgets)"; assert_rc 10 "${OUT%%|*}" "CASE: the mixed-case spelling also finds it (one key)"
PIDS+=("$(cat "$RAIL_RUN_DIR/acme-widgets/pr-170/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── AC: a `--run` that names the CLAIM dir is `no-run`, not a terminal no-verdict ─────────────
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-149/.starting"
printf '%s\n' "$$" > "$RAIL_RUN_DIR/fake-repo/pr-149/.starting/pid"
OUT="$(poll 149 --run .starting)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 24 "$RC" "NONRUN: '--run .starting' (the claim dir) is no-run, not gone-without-verdict"
assert_not_contains "$TXT" "gone-without-verdict" "NONRUN: and never a terminal no-verdict claim"

# ── AE: the bound must not depend on a readable mtime ─────────────────────────────────────────
# `record_young` falls back to the record's mtime. If an unreadable age reads as "young", an
# abstaining record blocks the PR for ever again — the exact defect the bound exists to close. So the
# fallback is exercised with a `stat` that fails: the record must be judged STALE, not young.
mkdir -p "$T/bin-nostat"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin-nostat/stat"
chmod +x "$T/bin-nostat/stat"
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-172/oldabstain"
printf '%s\n' "$$" > "$RAIL_RUN_DIR/fake-repo/pr-172/oldabstain/pid"
printf '0\n' > "$RAIL_RUN_DIR/fake-repo/pr-172/oldabstain/start"
printf 'fake/repo\n' > "$RAIL_RUN_DIR/fake-repo/pr-172/oldabstain/repo"
: > "$RAIL_RUN_DIR/fake-repo/pr-172/oldabstain/log"
printf 'oldabstain\n' > "$RAIL_RUN_DIR/fake-repo/pr-172/latest"
OUT="$(PATH="$T/bin-nostat:$PATH" FAKE_RAIL_SLEEP=6 call start 172)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "AGE: an UNREADABLE age is not 'young' — the bound still bounds"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-172/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── AE2: the no-incarnation branch is bounded by the same rule ────────────────────────────────
# `prev_in_flight` bounds a record that recorded NO incarnation by the age too. With no `created` and
# an UNREADABLE mtime, "young" would block the PR for ever; it must read as stale instead.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-174/halfdead"
printf 'fake/repo\n' > "$RAIL_RUN_DIR/fake-repo/pr-174/halfdead/repo"
: > "$RAIL_RUN_DIR/fake-repo/pr-174/halfdead/log"
printf 'halfdead\n' > "$RAIL_RUN_DIR/fake-repo/pr-174/latest"
OUT="$(PATH="$T/bin-nostat:$PATH" FAKE_RAIL_SLEEP=6 call start 174)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "AGE2: a no-incarnation record with no readable age does NOT block for ever"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-174/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── AE3: the CLAIM path answers the helper's THREE outcomes, and an UNREADABLE age REFUSES ────
# ⛔ INVERTED DELIBERATELY (agent-infra#4300), and the direction is the point. This arm used to demand
# that a pid-less claim with NO readable age be CLEARED, to keep #8175's "a stale flag blocks for ever"
# from coming back. That is the fail-OPEN direction of an admission guard: the losing launcher on CI
# shard (6) read a LIVE winner's claim whose `created` it could not see (the winner was mid-write) and
# whose mtime it could not read (its `stat` was failing the way a starved runner's forks do), called the
# unreadable age "stale", DELETED the live claim, and both launchers ran a rail — two merge attempts on
# one head. Reproduced 6/6 in the CONCURRENT/STARVED arm ABOVE (B3) with `date +%s`/`stat` failing. So: an age that
# cannot be READ is not evidence of abandonment, it is an abstention, and an abstention blocks.
# #8175 is still closed — the bound fires on everything it can POSITIVELY measure, which is the row after
# this one (a `created` epoch old enough), and the refusal prints the exact in-band remedy (#8175's real
# cost was a stale flag with NO remedy).
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-176/.starting"
OUT="$(PATH="$T/bin-nostat:$PATH" FAKE_RAIL_SLEEP=6 call start 176)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "AGE3: a pid-less claim whose age CANNOT be read REFUSES (fail-closed, not fail-open)"
assert_contains "$TXT" "CANNOT TELL" "AGE3: says the claim's state could not be determined"
assert_contains "$TXT" "rm -rf $RAIL_RUN_DIR/fake-repo/pr-176/.starting" "AGE3: prints the in-band remedy (#8175's real cost was having none)"
assert_contains "$TXT" "two rails on one PR" "AGE3: names why it refuses rather than clearing"
# …and the discriminating half: the #8175 bound still fires on an age it CAN measure, so the refusal
# above did not simply delete the bound. ⛔ A FRESH PR KEY ON PURPOSE: reusing pr-176 here made this row
# grade the LEFTOVER STATE instead of the bound — under the pre-fix script the row above fail-opens and
# leaves a live run for pr-176, so this one then refused on the live-run guard and reported a bound
# failure that had not happened (measured in the mutation run: old script + a fresh state root clears
# this claim with rc=0, i.e. the row is only meaningful on its own key).
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-175/.starting"
printf '%s\n' "$(( $(date +%s) - 600 ))" > "$RAIL_RUN_DIR/fake-repo/pr-175/.starting/created"
OUT="$(PATH="$T/bin-nostat:$PATH" FAKE_RAIL_SLEEP=6 call start 175)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "AGE3: a claim POSITIVELY older than the bound is still CLEARED — #8175 stays closed"
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-175/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")
# …and the discriminating half: a claim that IS young still REFUSES, which is the window the claim
# exists to close. Without this arm the bound could be deleted and the suite would still be green.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-177/.starting"
printf '%s\n' "$(date +%s)" > "$RAIL_RUN_DIR/fake-repo/pr-177/.starting/created"
OUT="$(call start 177)"; assert_rc 3 "${OUT%%|*}" "AGE3: a YOUNG pid-less claim still refuses a second start"
# ⛔ AND THE LIVE-CLAIM REFUSAL MUST NOT OFFER THE `rm -rf` REMEDY. A claim whose launcher is positively
# alive, or a young one that has not written its pid yet, is the two-rails-on-one-PR hazard itself: a
# refusal that hands the reader a delete command invites exactly the thing the guard exists to stop. Only
# the UNMEASURABLE-age case prints one. Without this row a future edit could add the remedy to every
# refusal and the suite would stay green.
assert_not_contains "$(call start 177)" "rm -rf" "AGE3: a YOUNG claim's refusal does NOT offer an rm -rf"
# ⛔ …and a `created` in the FUTURE is NOT a measurement of age either. It used to read as STALE and
# CLEAR the claim, so one NTP step-back between the winner's `created` write and the loser's read was
# enough to delete a LIVE claim — the same fail-open shape as the unreadable-mtime path, one clock step
# away instead of one failed fork. Own PR key, so the row grades the rule and not leftover state.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-165/.starting"
printf '%s\n' "$(( $(date +%s) + 600 ))" > "$RAIL_RUN_DIR/fake-repo/pr-165/.starting/created"
OUT="$(PATH="$T/bin-nostat:$PATH" call start 165)"; RC="${OUT%%|*}"
assert_rc 3 "$RC" "AGE3: a FUTURE created stamp is not a measurement of age — it REFUSES, never clears"
assert_contains "${OUT#*|}" "CANNOT TELL" "AGE3: and says so instead of guessing"

# ── AF: the recorded HOST comes from the SAME value as the recorded slug ──────────────────────
# `--repo [HOST/]OWNER/REPO` supplies a host and `normalize_slug` keeps only the last two components.
# When the host was still read from `origin`, a GHE target named that way was recorded as
# github.com/<slug> and its artifact check demanded a URL that host never serves — `landed`
# unreachable (fail-closed, but unleanable). Assert what was RECORDED, not what a poll prints.
OUT="$(FAKE_RAIL_SLEEP=6 call start 178 --repo ghe.example.com/acme/widgets)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "HOST: a HOST-prefixed --repo starts"
HOST_RID="$(printf '%s' "${OUT#*|}" | awk '/^started /{for(i=1;i<=NF;i++){if(index($i,"run=")==1){print substr($i,5)}}}')"
REC_HOST="$(cat "$RAIL_RUN_DIR/acme-widgets/pr-178/$HOST_RID/host" 2>/dev/null)"
if [ "$REC_HOST" = "ghe.example.com" ]; then ok "HOST: the run records the host its --repo value named"
else bad "HOST: recorded host='$REC_HOST' (want ghe.example.com)"; fi
PIDS+=("$(cat "$RAIL_RUN_DIR/acme-widgets/pr-178/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")
# …and a BARE owner/repo still takes the host from `origin`, so the arm above did not replace it.
OUT="$(FAKE_RAIL_SLEEP=6 RAIL_RUN_GH_HOST=git.example.com call start 179 --repo fake/repo)"; assert_rc 0 "${OUT%%|*}" "HOST: a bare --repo still resolves its host from origin"
BARE_RID="$(printf '%s' "${OUT#*|}" | awk '/^started /{for(i=1;i<=NF;i++){if(index($i,"run=")==1){print substr($i,5)}}}')"
BARE_HOST="$(cat "$RAIL_RUN_DIR/fake-repo/pr-179/$BARE_RID/host" 2>/dev/null)"
if [ "$BARE_HOST" = "git.example.com" ]; then ok "HOST: and records it (origin's host, not a constant)"
else bad "HOST: recorded host='$BARE_HOST' (want git.example.com)"; fi
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-179/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── AG: `start` validates `latest` as a path component, exactly as `status` does ──────────────
# `start` joins `latest` into a directory and probes a pid out of it, so a hand-edited or half-written
# value must not aim that probe outside the run root. The escape target here is a directory
# `prev_in_flight` WOULD judge in flight (no `rc`, no incarnation, young) — so without the guard the
# start refuses with exit 3 about a directory that is not this PR's, and with it the start proceeds.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-180" "$RAIL_RUN_DIR/escape"
printf 'fake/repo\n' > "$RAIL_RUN_DIR/escape/repo"; : > "$RAIL_RUN_DIR/escape/log"
printf '%s\n' "$(date +%s)" > "$RAIL_RUN_DIR/escape/created"
printf '../../escape\n' > "$RAIL_RUN_DIR/fake-repo/pr-180/latest"
OUT="$(FAKE_RAIL_SLEEP=6 call start 180)"; assert_rc 0 "${OUT%%|*}" "LATEST: a traversing latest is ignored by start, not probed"
if [ ! -f "$RAIL_RUN_DIR/escape/rc" ] && [ ! -f "$RAIL_RUN_DIR/escape/latest" ]; then ok "LATEST: and nothing was written outside the run root"
else bad "LATEST: the start wrote into the directory the escape named"; fi
PIDS+=("$(cat "$RAIL_RUN_DIR/fake-repo/pr-180/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")

# ── AH: the two newly-listed stems are head verdicts, and a read failure still abstains ───────
# Each is a SINGLE template whose unreadable sibling deliberately avoids the wording (see
# `require_draft`), so `refused` is positive support rather than a phrase that happens to match.
craft 181 draft rc=1 >/dev/null
printf 'admin-merge: ✗ BLOCK — PR #181 is a DRAFT, and gh refuses to merge a draft\n' > "$RAIL_RUN_DIR/fake-repo/pr-181/draft/log"
OUT="$(GH_MODE=open poll 181)"; assert_rc 20 "${OUT%%|*}" "STEM: 'PR #N is a DRAFT' is a refusal of this head"
craft 182 survived rc=1 >/dev/null
printf 'admin-merge: ✗ BLOCK — 3 failure(s) SURVIVED the re-run:\n' > "$RAIL_RUN_DIR/fake-repo/pr-182/survived/log"
OUT="$(GH_MODE=open poll 182)"; assert_rc 20 "${OUT%%|*}" "STEM: 'SURVIVED the re-run' is a refusal of this head"

# ── AD: an unrecognised `✗` line is an ABSTENTION, not a refusal ──────────────────────────────
# `refused` is a claim about a HEAD, so it needs positive support: the rail's own phrases say whether
# it judged the head or merely never got to it. #2412: the rail said "no classification attempted"
# and the PR merged four minutes later.
cat > "$T/bin/rail-noclass" <<'NOC'
#!/usr/bin/env bash
printf 'admin-merge: ✗ BLOCK — precondition unmet: run still in_progress — no classification attempted.\n'
exit 1
NOC
chmod +x "$T/bin/rail-noclass"
RAIL_RUN_RAIL="$T/bin/rail-noclass" call start 171 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 171)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "HEAD-VERDICT: 'no classification attempted' is NOT a refusal of this head"
assert_state "$TXT" unknown "HEAD-VERDICT: it abstains"
assert_contains "$TXT" "NOT a refusal" "HEAD-VERDICT: and says plainly that it is not a refusal"

# ── AF: the whole base-red family abstains — the rail calls it a RE-MEASUREMENT, not a verdict ──
# `admin-merge.sh:8485` says of this family, verbatim: "The refusal is a re-measurement request,
# never a verdict on the PR", and :8433 names the remedy ("RE-MEASURE against the current base, then
# re-run the rail"). So no line in it is a judgement of the head. `HAS NOT MEASURED IT` and
# `EVALUATED AGAINST AN OLDER BASE` were listed as head verdicts, so `refused` told a lane its HEAD was
# bad while its remedy was to update the branch and re-run — the #2412 cost (a lane abandoning a
# mergeable PR) re-bought through a stem. `BASE PARENT COULD NOT BE READ` is the read failure that
# proves the stem "base is red" admits one. All three abstain. Fixtures are the rail's own lines.
mk_rail() { printf '#!/usr/bin/env bash\nprintf "admin-merge: ✗ BLOCK — %s\\n" %s\nexit 1\n' "$2" "'$3'" > "$T/bin/rail-$1"; chmod +x "$T/bin/rail-$1"; }
mk_rail basesurface "THE BASE IS RED AND THIS PR HAS NOT MEASURED IT (a STALE surface)." x
mk_rail baselag "THE BASE IS RED AND THIS PR WAS EVALUATED AGAINST AN OLDER BASE (a LAGGING MERGE REF)." x
mk_rail baseunread "THE BASE IS RED AND THE MERGE REF'S BASE PARENT COULD NOT BE READ." x
RAIL_RUN_RAIL="$T/bin/rail-basesurface" call start 160 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 160)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "BASE-RED: 'HAS NOT MEASURED IT' is a RE-MEASUREMENT request, not a head verdict"
assert_contains "$TXT" "HAS NOT MEASURED IT" "BASE-RED: the abstention still prints the rail's own line (the reader can act on it)"
RAIL_RUN_RAIL="$T/bin/rail-baselag" call start 161 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 161)"; assert_rc 25 "${OUT%%|*}" "BASE-RED: 'EVALUATED AGAINST AN OLDER BASE' also abstains (re-measure, do not abandon)"
RAIL_RUN_RAIL="$T/bin/rail-baseunread" call start 162 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 162)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "BASE-RED: 'BASE PARENT COULD NOT BE READ' is NOT a head verdict"
assert_state "$TXT" unknown "BASE-RED: it abstains"

# ── AF2: a MISCONFIGURATION and a CALLER FLAG are not head verdicts either — and the TREE and the
# CONFLICT still are. Every kept stem is pinned here, so deleting one reddens this block (the doc
# claims exactly that, and before this block two of the eight stems had no arm at all).
mk_rail nevertestedmain "the lane 'ci' never TESTED main, so there is no baseline." x
RAIL_RUN_RAIL="$T/bin/rail-nevertestedmain" call start 167 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 167)"; assert_rc 25 "${OUT%%|*}" "STEM: 'never TESTED main' is a MISCONFIGURATION (invocation remedy), so it abstains"
mk_rail norerun "the base reproduction cleared the residual, but --no-rerun denies the E5 second sample the re-run would take. No merge." x
RAIL_RUN_RAIL="$T/bin/rail-norerun" call start 168 >/dev/null
OUT="$(GH_MODE=open wait_state unknown 168)"; assert_rc 25 "${OUT%%|*}" "STEM: '--no-rerun' is the CALLER's flag, so it abstains"
mk_rail treeisred "THE TREE THIS PR PRODUCES IS RED." x
RAIL_RUN_RAIL="$T/bin/rail-treeisred" call start 169 >/dev/null
OUT="$(GH_MODE=open wait_state refused 169)"; assert_rc 20 "${OUT%%|*}" "STEM: 'THE TREE THIS PR PRODUCES IS RED' IS a head verdict (kept)"
mk_rail conflicted "CONFLICTED — GitHub cannot compute a merge of head into the base (mergeable=false), so refs/pull/170/merge is ABSENT or STALE." x
RAIL_RUN_RAIL="$T/bin/rail-conflicted" call start 170 >/dev/null
OUT="$(GH_MODE=open wait_state refused 170)"; assert_rc 20 "${OUT%%|*}" "STEM: 'CONFLICTED' IS a head verdict (kept — no re-measurement clears it)"

# ── AF3: a knob that cannot be read must not DISARM the bound it feeds ─────────────────
# Both bounds are compared with `[ -le ]`, which ERRORS on a non-numeric operand — and an erroring
# test lands on `younger_than`'s NOT-MEASURABLE outcome (`rc 2`), which the RECORD path does not block
# on, so an invalid `RAIL_RUN_RECORD_MAX` would fail open and a SECOND rail could start on the same PR.
# (The claim path refuses on rc 2 since the three-outcome change, so it is no longer the disarmed half —
# the load-time guard is still required because the guard must not be safe only by which caller happens
# to be strict.) Refused at load, naming the knob, and no rail is spawned.
n_before="$(rail_invocations 171)"
OUT="$(RAIL_RUN_CLAIM_MAX=abc call start 171)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" "KNOB: an unreadable RAIL_RUN_CLAIM_MAX is refused (it used to disable the one-rail guard)"
assert_contains "$TXT" "RAIL_RUN_CLAIM_MAX" "KNOB: and the refusal names the knob"
OUT="$(RAIL_RUN_RECORD_MAX=0 call start 171)"; assert_rc 2 "${OUT%%|*}" "KNOB: a zero bound is refused too (an all-stale bound is the fail-open direction)"
if [ "$(rail_invocations 171)" = "$n_before" ]; then ok "KNOB: and no rail was spawned for either"
else bad "KNOB: a rail was spawned despite an unreadable bound"; fi

# ── AG: another HOST holding the same owner/repo/number is not this PR ───────────────────────
craft 163 otherhost rc=0 >/dev/null
# A suffix test accepts this one: the PATH names this repo and this PR, the HOST does not.
OUT="$(GH_MODE=otherhost poll 163)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "HOST: a MERGED read from another host is NOT a landing"
assert_state "$TXT" unknown "HOST: it abstains"
OUT="$(GH_MODE=merged poll 163)"; assert_rc 0 "${OUT%%|*}" "HOST: the same run lands when the host matches"

# ── AG1b: the abstention NAMES the host it compared, and the knob that pins it ─────────────────
# `unknown` is the correct state here, and on its own it is not actionable: the run RECORDS the host
# at `start`, so a line that omits it leaves a lane unable to tell "my origin names a mirror" from
# "the forge is down" — and it re-polls a run that can never resolve. The line names the recorded
# host and the override, so the reader's next action is visible in the same row.
craft 184 hostmismatch rc=0 host=ghe.example.com >/dev/null
OUT="$(GH_MODE=merged poll 184)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "HOST-ABSTAIN: a github.com URL is not this run's landing"
assert_contains "$TXT" "on host ghe.example.com" "HOST-ABSTAIN: the abstention names the RECORDED host"
assert_contains "$TXT" "RAIL_RUN_GH_HOST" "HOST-ABSTAIN: and names the knob that pins it"

# ── AG1c: a run that recorded NO host spells out the default it actually compared ─────────────
# The tempting implementation is `sed 's/^$/github.com/'` over `file_or_empty "$rd/host"` — and it is
# WRONG: `file_or_empty` `tr -d`s every newline, so a missing/empty host file yields ZERO BYTES and sed
# emits NOTHING for empty input (a substitution needs a line to sit on). The row then reads `on host  —`
# with an empty host, in exactly the branch whose comment promises the default. `github.com` here is not
# decoration: it is the value `pr_url_names` compared with (`${4:-github.com}`), so a row that omits it
# tells the reader nothing about what failed. This arm reddens if the default is ever moved back into
# sed, which is how the empty-host rendering was found (#2959 review, P1).
# ⛔ `GH_MODE=otherhost`, NOT `fail`: a FAILING gh makes `pr_state` return at its `|| return 0` BEFORE
# `pr_url_names` is ever called, so an arm built on `fail` is satisfied without the comparison running
# at all (#2959 review, cycle 2, P2). `otherhost` serves `https://ghe.example.com/…`, so the abstention
# is CAUSED by the comparison against the `github.com` default.
# ⛔ WHAT THIS ARM PINS, STATED EXACTLY (#2959 review, cycle 3, P2): the MESSAGE's default. The
# comparator's own default is a SEPARATE literal (`pr_url_names` `${4:-github.com}`), so this arm alone
# would stay green if the two diverged. That second default is pinned by arm AG above — `craft 163
# otherhost rc=0` records no host, and `GH_MODE=merged poll 163` then LANDS against
# `https://github.com/fake/repo/pull/163`, which is only possible if the comparator defaulted to
# `github.com`. Two arms, one value each.
craft 185 nohost rc=0 >/dev/null   # no `host=` kv: this run recorded none
OUT="$(GH_MODE=otherhost poll 185)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "HOST-DEFAULT: a URL on another host abstains, caused BY the default comparison"
assert_contains "$TXT" "on host github.com" "HOST-DEFAULT: the abstention spells out the DEFAULT host it compared"
assert_contains "$TXT" "start a new run" "HOST-DEFAULT: and the remedy names the action that can change a RECORDED host (a re-poll cannot)"
assert_contains "$TXT" "RAIL_RUN_REPO_SLUG" "HOST-DEFAULT: and names the identity pin that OUTRANKS the knob (else the advice is inert)"
# ⛔ ONE CAUSE, ONE REMEDY (#2959 review, cycle 4, P2). This arm's cause is a DIFFERENT HOST, so the
# note must NOT send the reader to `--repo` (a wrong identity records another wrong host) and must not
# blame a read that SUCCEEDED. Those remedies live on their own arms below, where their cause is built.
assert_not_contains "$TXT" "check --repo" "HOST-DEFAULT: a host mismatch does NOT send the reader to --repo"
assert_not_contains "$TXT" "did not complete" "HOST-DEFAULT: and does not blame a read that DID complete"

# ── AG1f: the three abstention causes carry three DIFFERENT remedies ──────────────────────────
# `pr_state` now names WHICH comparison failed, so each cause gets only its own sentence. Before this,
# ONE static blob was printed for every cause: a transient `gh` 502 was told to "start a new run" (a
# SECOND merge attempt for a read that only needed a re-poll), and a run whose liveness was unresolved
# was told to do the one thing `start` REFUSES while it may still be alive. Each arm builds ONE cause.
# (a) the READ failed — nothing was compared, so re-polling is the remedy and a new run is not.
craft 189 readfail rc=137 >/dev/null
OUT="$(GH_MODE=fail poll 189)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "READ-FAIL: a failed gh read against a killed run still abstains"
assert_contains "$TXT" "did not complete" "READ-FAIL: the note blames the READ, not the host"
assert_contains "$TXT" "re-poll" "READ-FAIL: and points at a re-poll"
assert_not_contains "$TXT" "start a new run" "READ-FAIL: a second merge attempt is NOT prescribed for a transient read"
assert_not_contains "$TXT" "check --repo" "READ-FAIL: and it is not blamed on the identity"
# (b) SAME host, different repo/PR — the host matched, so the fault is the IDENTITY. ⛔ A POLL CANNOT
# MOVE IT: re-polling the RECORDED slug reproduces the same url, and naming a different `--repo` is
# refused by `derive` as an identity mismatch. So `--repo` alone is NOT the remedy — the only thing
# that records a new identity is a NEW RUN, which is why this arm asserts one (#2959 review, cycle 5,
# P1). The earlier arm asserted the OPPOSITE (`not_contains "start a new run"`, labelled "a new run
# would record the wrong host again") — false for this cause: the host MATCHED, and `start` records the
# host from the identity value, so a new run with the url's own owner/repo records the right host.
craft 190 wrongidentity rc=0 >/dev/null
OUT="$(GH_MODE=wrongrepo poll 190)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "WRONG-ID: a same-host url naming another repo abstains"
assert_contains "$TXT" "wrong IDENTITY" "WRONG-ID: the note names the identity, not the host"
assert_contains "$TXT" "start a new run" "WRONG-ID: and prescribes the ONLY action that records a new identity"
assert_contains "$TXT" "--repo" "WRONG-ID: naming the correct --repo as what the new run must carry"
assert_contains "$TXT" "--repo github.com/" "WRONG-ID: and SPELLING the host it just proved right — a BARE owner/repo supplies no host, so start would re-record RAIL_RUN_GH_HOST/origin (#2959 review, cycle 6, P2)"
assert_contains "$TXT" "BARE" "WRONG-ID: and saying why the bare form is not enough, so the reader does not shorten it"
assert_not_contains "$TXT" "DIFFERENT host" "WRONG-ID: and does not blame the host that MATCHED"
# (c) the run may STILL BE ALIVE — the host remedy must not be prescribed as an action to take NOW,
#     because `start` refuses a new run while `prev_in_flight` holds (RAIL_RUN_RECORD_MAX, 24 h). This
#     is the `rail_liveness=unknown` branch the round-3 diff newly made print the note; NO arm reached
#     it before (`rg -n railpid scripts/rail-run.test.sh` had only the START record-fields loop).
#     `pid=999999` is positively gone; `railstart=abc` makes the RAIL's probe ABSTAIN (exit 2).
craft 191 livemismatch pid=999999 start=0 railpid=$$ railstart=abc >/dev/null
OUT="$(GH_MODE=otherhost poll 191)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "LIVE-HOST: a host mismatch on a possibly-live run still abstains"
assert_state "$TXT" unknown "LIVE-HOST: it claims neither a death nor a landing"
assert_contains "$TXT" "refusal is BOUNDED" "LIVE-HOST: the note says the start refusal is BOUNDED, not indefinite"
assert_contains "$TXT" "RAIL_RUN_RECORD_MAX" "LIVE-HOST: and names the bound that ends it"
# ⛔ SINGLE-QUOTED ON PURPOSE: in a DOUBLE-quoted string the backticks are COMMAND SUBSTITUTION, so
# this label rendered as "proof  never requires" and printed `prev_in_flight: command not found` into
# the shard's log (CI run 43195539277). The label is prose; it must never be run.
assert_not_contains "$TXT" "positively gone" 'LIVE-HOST: so it does not demand a proof `prev_in_flight` never requires'
assert_not_contains "$TXT" "and start a new run" "LIVE-HOST: and so it does not tell the reader to start one NOW"

# ── AG1g: the POSITIVELY-GONE path had NO arm, and it is the common terminal one ──────────────
# `read_artifact 1` at the "recorder GONE, rail not alive, no exit status" branch is where most runs
# end. Reverting that ONE token to `read_artifact` left the suite at 237/0 (measured, #2959 review,
# cycle 5, P1) — the run_over gate was UNPINNED on the branch that matters most, and the regression is
# silent and points the wrong way: a FINISHED run would be handed the "while this record may still look
# live" caveat, i.e. told to re-poll a record that no longer blocks anything. `pid=999999` is positively
# gone and no `railpid` is recorded, so the probe reaches the fall-through branch (#2959 review, cycle
# 5, P1).
craft 192 gone pid=999999 start=0 >/dev/null
OUT="$(GH_MODE=otherhost poll 192)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "GONE-HOST: a host mismatch on a positively-gone run still abstains"
assert_state "$TXT" unknown "GONE-HOST: it claims neither a landing nor a death"
assert_contains "$TXT" "start a new run" "GONE-HOST: a finished run IS told to start a new run (nothing can refuse it)"
assert_not_contains "$TXT" "BOUNDED" "GONE-HOST: and is NOT given the while-it-may-still-be-live caveat"

# ── AG1h: a read that names NO url compared nothing, so it is not a host verdict ──────────────
# `--jq '.url // "-"'` emits `-` when gh answers with no url. Dropping `pr_state`'s `case "$url" in
# ''|-) return 12` lets it fall through to `uhost=""`, i.e. `return 13` — a DIFFERENT host, which
# prescribes a new merge attempt for a read that was never compared. No fixture produced a url-less
# answer before this arm (#2959 review, cycle 5, P2).
craft 193 nourl rc=0 >/dev/null
OUT="$(GH_MODE=nourl poll 193)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "NO-URL: a read with no url abstains"
assert_contains "$TXT" "did not complete" "NO-URL: it is reported as a READ failure"
assert_not_contains "$TXT" "DIFFERENT host" "NO-URL: not as a host mismatch — no comparison ran"

# ── AG1e: the reason line reaches the paths that ALREADY COMPUTED it ──────────────────────────
# `read_artifact` sets `abstain_why`, and the no-incarnation branch used to print `read <log> and
# re-poll` with NO cause — a `pr_state=not-read` row whose reader still cannot tell "my origin names a
# mirror" from "the forge is down". The datum was in hand and unread, which is the one failure mode
# this file's own doctrine calls out. Rendered before the fix: `unknown … liveness=unknown`, `no
# incarnation recorded — with no exit status this is an ABSTENTION…`, `read …/log and re-poll` — and
# nothing about the host. This arm reddens if `note_abstain` is dropped from that branch (#2959
# review, cycle 3, P2).
craft 188 noinc >/dev/null   # no rc, no pid: the liveness probe has NO incarnation to judge
OUT="$(GH_MODE=fail poll 188)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "HOST/REASON: no incarnation + an unreadable artifact abstains"
assert_state "$TXT" unknown "HOST/REASON: it does not claim a death or a landing"
assert_contains "$TXT" "on host github.com" "HOST/REASON: the abstention's reason reaches the no-incarnation branch too"

# ── AG1d: a host-naming IDENTITY pin outranks the knob, and the note says so ──────────────────
# `start` writes `${host_hint:-$(resolve_host)}`, and `RAIL_RUN_GH_HOST` lives INSIDE `resolve_host`,
# so a host-naming `--repo`/`RAIL_RUN_REPO_SLUG` makes the knob UNREAD. ⛔ THAT PRECEDENCE PREDATES
# THIS PR (`#2912` round 7), so the recorded-host half below is a REGRESSION GUARD, not a discriminator
# of this diff — stated rather than implied, and `docs/ops/rail-run.md`'s "every arm names the guard it
# discriminates" is about the guard, which a regression guard names honestly too (#2959 review, cycle
# 3, P2 — a cycle-3 finding also claimed AG1b discriminates nothing; that half is FALSIFIED, AG1b
# reddens against `origin/main`: 209 passed / 4 failed, measured by cycle 2).
# The NOTE half IS this diff's: the sentence must name the pin that outranks the knob, or a lane does
# exactly what it is told and records the SAME pin host again.
PIN_DIR="$T/host-pin"; mkdir -p "$PIN_DIR"
git -C "$PIN_DIR" init -q >/dev/null 2>&1
git -C "$PIN_DIR" remote add origin 'https://github.com/acme/widgets.git' >/dev/null 2>&1
OUT="$(cd "$PIN_DIR" && RAIL_RUN_REPO_SLUG=pin.example.com/acme/widgets RAIL_RUN_GH_HOST=knob.example.com FAKE_RAIL_SLEEP=1 "$BASH_BIN" "$RR" start 186 2>&1)"
assert_rc 0 "$?" "HOST/PRECEDENCE: start with a host-naming identity pin AND the knob set"
PIN_ID="$(run_id_of "$OUT")"
PIDS+=("$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-186/$PIN_ID" pid)")
PIN_HOST="$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-186/$PIN_ID" host)"
if [ "$PIN_HOST" = "pin.example.com" ]; then
  ok "HOST/PRECEDENCE: the identity pin outranks RAIL_RUN_GH_HOST (recorded pin.example.com, not knob.example.com)"
else
  bad "HOST/PRECEDENCE: recorded host='$PIN_HOST' (want pin.example.com) — the identity pin must outrank the knob"
fi
craft 187 pinhost rc=0 host=pin.example.com >/dev/null
OUT="$(GH_MODE=otherhost poll 187)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "HOST/PRECEDENCE: the pin's host is not this run's landing either"
assert_contains "$TXT" "on host pin.example.com" "HOST/PRECEDENCE: the abstention names the PIN's host"
assert_contains "$TXT" "outranks it" "HOST/PRECEDENCE: and says the pin outranks the knob, so the remedy is not inert"

# ── AG2: the host is RESOLVED from `origin`, not assumed to be github.com ────────────────────
# Every arm above PINS the host (`RAIL_RUN_GH_HOST` or a hand-built run dir), so `resolve_host` had
# no coverage at all — and it validated the host BEFORE stripping the `user@` prefix, so an ssh
# remote degraded to `github.com` and `landed` became UNREACHABLE on any non-github checkout while
# this suite stayed green. These two arms start a run in a real checkout whose `origin` carries a
# userinfo prefix and assert what the run RECORDED, which is the only thing the artifact check reads.
resolve_host_arm() { # <label> <remote-url> <pr>
  local label="$1" url="$2" pr="$3" dir out rc id got
  dir="$T/host-$pr"
  mkdir -p "$dir"; git -C "$dir" init -q >/dev/null 2>&1
  git -C "$dir" remote add origin "$url" >/dev/null 2>&1
  out="$(cd "$dir" && RAIL_RUN_REPO_SLUG= RAIL_RUN_GH_HOST= FAKE_RAIL_SLEEP=1 "$BASH_BIN" "$RR" start "$pr" 2>&1)"; rc=$?
  assert_rc 0 "$rc" "HOST/RESOLVE: start in a checkout whose origin is $label"
  id="$(run_id_of "$out")"
  PIDS+=("$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-$pr/$id" pid)")
  got="$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-$pr/$id" host)"
  if [ "$got" = "ghe.example.com" ]; then
    ok "HOST/RESOLVE: $label records host=ghe.example.com (the userinfo prefix is not the host)"
  else
    bad "HOST/RESOLVE: $label recorded host='$got' (want ghe.example.com) — a @-prefixed remote must not degrade to github.com"
  fi
  got="$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-$pr/$id" repo)"
  if [ "$got" = "acme/widgets" ]; then ok "HOST/RESOLVE: $label also records the repo identity (acme/widgets)"
  else bad "HOST/RESOLVE: $label recorded repo='$got' (want acme/widgets)"; fi
}
resolve_host_arm "an scp-form ssh remote (git@host:owner/repo)" 'git@ghe.example.com:acme/widgets.git' 164
resolve_host_arm "an https remote with userinfo (https://user@host/owner/repo)" 'https://user@ghe.example.com/acme/widgets.git' 165

# ── AF4: an ssh TRANSPORT port is not the host ─────────────────────────────────────────
# `ssh://git@host:22/…` records a port the artifact URL never carries, so `pr_url_names` demanded an
# https URL with `:22` and `landed` was unreachable. The https-with-port case must KEEP its port: a
# GHE on :8443 really does serve URLs that carry it.
resolve_host_arm "an ssh:// remote with its transport port (ssh://git@host:22/owner/repo)" 'ssh://git@ghe.example.com:22/acme/widgets.git' 172
HOST_PORT_DIR="$T/host-173"; mkdir -p "$HOST_PORT_DIR"
git -C "$HOST_PORT_DIR" init -q >/dev/null 2>&1
git -C "$HOST_PORT_DIR" remote add origin 'https://ghe.example.com:8443/acme/widgets.git' >/dev/null 2>&1
OUT="$(cd "$HOST_PORT_DIR" && RAIL_RUN_REPO_SLUG= RAIL_RUN_GH_HOST= FAKE_RAIL_SLEEP=1 "$BASH_BIN" "$RR" start 173 2>&1)"
RP_ID="$(run_id_of "$OUT")"
PIDS+=("$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-173/$RP_ID" pid)")
RP_HOST="$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-173/$RP_ID" host)"
if [ "$RP_HOST" = "ghe.example.com:8443" ]; then ok "HOST/RESOLVE: an https remote KEEPS its port (the URL carries it)"
else bad "HOST/RESOLVE: https-with-port recorded host='$RP_HOST' (want ghe.example.com:8443)"; fi


# ── AG3: the PIN's host is the host, exactly as `--repo`'s is ──────────────
# `RAIL_RUN_REPO_SLUG` is the documented seam for a checkout whose `origin` does not name its repo, and
# it is spelled `[HOST/]OWNER/REPO` exactly as `--repo` is — but `raw_slug` was captured from ARGV
# alone, so the pin's host was discarded and `origin` (the one source a pinned identity says nothing
# about) was asked instead. A GHE pin in a remote-less checkout therefore recorded `github.com/<slug>`,
# whose artifact check demanded a URL that host never serves: fail-closed, but `landed` unreachable —
# the same unleanable run the `@`-prefix and `--repo` arms above exist to prevent. Assert what was
# RECORDED, then that the landing actually becomes reachable.
PIN_DIR="$T/host-pin"; mkdir -p "$PIN_DIR"
OUT="$(cd "$PIN_DIR" && RAIL_RUN_REPO_SLUG=ghe.example.com/acme/widgets RAIL_RUN_GH_HOST= FAKE_RAIL_SLEEP=1 "$BASH_BIN" "$RR" start 166 2>&1)"; RC=$?
assert_rc 0 "$RC" "HOST/PIN: a HOST-prefixed RAIL_RUN_REPO_SLUG starts"
PIN_RID="$(run_id_of "$RC|$OUT")"
PIDS+=("$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-166/$PIN_RID" pid)")
PIN_HOST="$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-166/$PIN_RID" host)"
if [ "$PIN_HOST" = "ghe.example.com" ]; then ok "HOST/PIN: the run records the host its pin named"
else bad "HOST/PIN: recorded host='$PIN_HOST' (want ghe.example.com) — the pin's host must not be re-read from origin"; fi
PIN_REPO="$(rd_field "$RAIL_RUN_DIR/acme-widgets/pr-166/$PIN_RID" repo)"
if [ "$PIN_REPO" = "acme/widgets" ]; then ok "HOST/PIN: and the normalised repo identity (acme/widgets)"
else bad "HOST/PIN: recorded repo='$PIN_REPO' (want acme/widgets)"; fi
OUT="$(GH_MODE=otherhost wait_state landed 166 --repo acme/widgets --run "$PIN_RID")"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "HOST/PIN: a MERGED read ON THE PINNED HOST is a landing (the payoff: the run can be landed)"
OUT="$(GH_MODE=merged poll 166 --repo acme/widgets --run "$PIN_RID")"; RC="${OUT%%|*}"
assert_rc 25 "$RC" "HOST/PIN: the same path on github.com is NOT this run's landing"

# ── X: the recorder's own liveness blocks a start ─────────────────────────
# The recorder is the only incarnation for the first instants of every launch, so a record with a
# LIVE pid, an accurate `start` and NO `railpid` is the COMMON window — and starting a second rail
# there is exactly the double merge attempt the claim exists to prevent.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-145/live"
printf '%s\n' "$$" > "$RAIL_RUN_DIR/fake-repo/pr-145/live/pid"
printf '%s\n' "$( . "$SCRIPT_DIR/lib/pid-identity.sh"; pid_start_epoch "$$" 2>/dev/null || printf 0 )" \
  > "$RAIL_RUN_DIR/fake-repo/pr-145/live/start"
: > "$RAIL_RUN_DIR/fake-repo/pr-145/live/log"
printf 'fake/repo\n' > "$RAIL_RUN_DIR/fake-repo/pr-145/live/repo"
printf 'live\n' > "$RAIL_RUN_DIR/fake-repo/pr-145/latest"
OUT="$(call start 145)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 3 "$RC" "RECORDER-LIVE: a positively live recorder blocks a second start"
assert_contains "$TXT" "may still be alive" "RECORDER-LIVE: and says so"

# ── Y: the KEY is not the identity — an aliasing key must not answer for another repo ──────────
# repo_key maps `/` to `-`, which is not injective: a/b-c and a-b/c share one key.
RD146="$RAIL_RUN_DIR/a-b-c/pr-146/runcraft"
mkdir -p "$RD146"
printf 'a/b-c\n' > "$RD146/repo"
printf '0\n' > "$RD146/rc"
: > "$RD146/log"
printf '2026-10-27T07:00:00Z\n' > "$RD146/started"
printf 'runcraft\n' > "$RAIL_RUN_DIR/a-b-c/pr-146/latest"
OUT="$(poll 146 --repo a-b/c)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 25 "$RC" "ALIAS-KEY: a poll naming a repo this run did not record abstains (the key is shared)"
assert_contains "$TXT" "identity=mismatch" "ALIAS-KEY: and names the mismatch"
OUT="$(poll 146 --repo a/b-c)"; assert_rc 0 "${OUT%%|*}" "ALIAS-KEY: the recorded identity reads normally"

# ── Y2: `latest` is a path component — a hand-edited one cannot point outside the run root ────
# The escape target EXISTS and looks like a finished run, so a validator-free join would answer with
# it (rc=0 + MERGED ⇒ `landed`) instead of `no-run`: the arm can only pass by refusing the join.
mkdir -p "$RAIL_RUN_DIR/alias"
printf 'fake/repo\n' > "$RAIL_RUN_DIR/alias/repo"
printf '0\n' > "$RAIL_RUN_DIR/alias/rc"
: > "$RAIL_RUN_DIR/alias/log"
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-147"
printf '../../alias\n' > "$RAIL_RUN_DIR/fake-repo/pr-147/latest"
OUT="$(poll 147)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 24 "$RC" "LATEST: an unusable 'latest' is treated as absent, never joined into a path"
assert_not_contains "$TXT" "alias" "LATEST: and is not echoed back as a run"

# ── Y2b: a `latest` that names a NON-RUN directory is no-run, like `--run` ───────────────────
# The claim dir passes the path-component validation (it is a legal name), so only the is-a-run test
# stops it from being answered about.
mkdir -p "$RAIL_RUN_DIR/fake-repo/pr-173/.starting"
printf '%s\n' "$$" > "$RAIL_RUN_DIR/fake-repo/pr-173/.starting/pid"
printf '.starting\n' > "$RAIL_RUN_DIR/fake-repo/pr-173/latest"
OUT="$(poll 173)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 24 "$RC" "LATEST-NONRUN: a 'latest' naming the claim dir is no-run, not a state about nobody"
assert_not_contains "$TXT" "gone-without-verdict" "LATEST-NONRUN: never a terminal no-verdict claim"

# ── Y3: rc=2 is a claim about the INVOCATION, so it does not need the artifact ────────────────
craft 148 usage rc=2 >/dev/null
printf 'admin-merge: a PR number is required\n' > "$(rundir 148 usage)/log"
OUT="$(GH_MODE=fail poll 148)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 20 "$RC" "RC2: a usage refusal is refused (20) even when the artifact read abstains"
assert_state "$TXT" refused "RC2: it never analysed the head, so the PR read is irrelevant"

# ── Q: path components are validated, not joined ───────────────────────────
# `..` cannot name a repository, so the run refuses to begin at all (exit 2) instead of keying on a
# hashed spelling of it: an identity is REQUIRED to start, because no artifact read can be verified
# without one.
OUT="$(call start 143 --repo ..)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" "TRAVERSAL: --repo .. cannot name a repository, so the start is refused"
assert_contains "$TXT" "cannot tell which repository" "TRAVERSAL: and says why"
if [ -d "$(dirname "$RAIL_RUN_DIR")/pr-143" ]; then bad "TRAVERSAL: run state escaped the run root (~/pr-143)"
else ok "TRAVERSAL: nothing was written outside the run root"; fi
# a [HOST/]OWNER/REPO spelling is NORMALISED, so one repository cannot be reached through two
# identities (which would be two keys, and two rails)
OUT="$(FAKE_RAIL_SLEEP=6 call start 144 --repo github.com/acme/widgets)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "SLUG: a [HOST/]OWNER/REPO spelling is accepted"
OUT="$(poll 144 --repo acme/widgets)"; assert_rc 10 "${OUT%%|*}" "SLUG: and it is NORMALISED, so the short spelling finds the same run"
PIDS+=("$(cat "$RAIL_RUN_DIR/acme-widgets/pr-144/"*/pid 2>/dev/null | tr '\n' ' ' | awk '{print $1}')")
OUT="$(poll 5 --run ../../etc)"; assert_rc 2 "${OUT%%|*}" "TRAVERSAL: --run with a path separator is refused"
OUT="$(poll 5 --run ..)"; assert_rc 2 "${OUT%%|*}" "TRAVERSAL: --run .. is refused"
OUT="$(call start 5 --repo)"; assert_rc 2 "${OUT%%|*}" "ARGS: a dangling --repo is refused, not reinterpreted"
OUT="$(poll 5 --run)"; assert_rc 2 "${OUT%%|*}" "ARGS: a dangling --run is refused"
# …and so is a flag where a VALUE belongs. A repo slug cannot begin with `-`, so this shape is always a
# caller mistake — but it used to be SILENT: `start` took `--run` as the repo name (then fell back to
# `origin` for the identity, forwarding the mangled pair to the rail), and `status` let the second flag
# overwrite the still-pending `want`, answering about the NEWEST run for a caller who pinned run A.
OUT="$(call start 5 --repo --run --repo acme/widgets)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" "ARGS: a FLAG in --repo's value slot is refused by start (even when a later --repo would supply one)"
assert_contains "$TXT" "needs a value" "ARGS: and start names the flag that lost its value"
OUT="$(poll 7 --run --repo fake/repo)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" "ARGS: a FLAG in --run's value slot is refused by status"
assert_contains "$TXT" "--run needs a value" "ARGS: and status names --run (the pin that would have been lost)"
OUT="$(poll 7 --repo --run runA)"; assert_rc 2 "${OUT%%|*}" "ARGS: a FLAG in --repo's value slot is refused by status too"
# …and an EMPTY value is neither a flag nor an identity. `--repo "$REPO"` with `REPO` unset (or
# `--repo=`) used to pass both checks above, set `id_from_argv=1`, fall back to the pin/`origin` for the
# SLUG — and then SKIP the forward step because argv had "supplied" the identity, handing the rail an
# EMPTY `--repo` that `admin-merge.sh` reads as "not explicit" and resolves from the CHECKOUT. The run
# graded one repo while the rail merged another (the #2235/`--repo=X` class, through a third shape).
OUT="$(call start 5 --repo "")"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" "ARGS: an EMPTY --repo value is refused by start (not silently re-resolved)"
assert_contains "$TXT" "names no repository" "ARGS: and the refusal says the value named no repository"
n_before="$(rail_invocations 5)"
OUT="$(call start 5 --repo=)"; assert_rc 2 "${OUT%%|*}" 'ARGS: the EMPTY `--repo=` spelling is refused too'
if [ "$(rail_invocations 5)" = "$n_before" ]; then ok "ARGS: and no rail was spawned for either empty --repo"
else bad "ARGS: an empty --repo reached the rail (a run graded a repo it did not target)"; fi
# The same shape on the other side: `--run=` (or `--run "$RID"` with `RID` unset) was read as ABSENT, so a
# poller that pinned run A was silently shown the NEWEST run — `landed` included.
OUT="$(poll 5 --run=)"; RC="${OUT%%|*}"; TXT="${OUT#*|}"
assert_rc 2 "$RC" 'ARGS: an EMPTY --run value is refused (it used to follow `latest`)'
assert_contains "$TXT" "--run needs a value" "ARGS: and names --run"
OUT="$(poll 5 --run "")"; assert_rc 2 "${OUT%%|*}" "ARGS: the two-token EMPTY --run is refused too"
OUT="$(poll 5 --repo=)"; assert_rc 2 "${OUT%%|*}" "ARGS: an EMPTY --repo value is refused by status"
OUT="$(poll 5 --repo "")"; assert_rc 2 "${OUT%%|*}" "ARGS: the two-token EMPTY --repo is refused by status too"

# ── Z: a stale TERMINAL run does not block a new start ─────────────────────
OUT="$(GH_MODE=open call start 105)"; RC="${OUT%%|*}"
assert_rc 0 "$RC" "STALE: a finished earlier run does not block a new start (its dir is evidence, not a lock)"

# ── (#3567) fail-closed linked/unknown/symlink/tampered-rail trust checks ────
WT_R="$T/wt-trust-3567"
mkdir -p "$WT_R/main/scripts/lib" "$WT_R/flat/scripts/lib" "$WT_R/corrupt/scripts/lib" "$WT_R/state"
git -C "$WT_R/main" init -q -b main
git -C "$WT_R/main" config user.email test@example.com
git -C "$WT_R/main" config user.name test
for _rf in rail-run.sh lib/pid-identity.sh lib/worktree-trust.sh; do
  cp "$SCRIPT_DIR/$_rf" "$WT_R/main/scripts/$_rf"
  cp "$SCRIPT_DIR/$_rf" "$WT_R/flat/scripts/$_rf"
  cp "$SCRIPT_DIR/$_rf" "$WT_R/corrupt/scripts/$_rf"
done
printf '#!/bin/sh\nexit 0\n' > "$WT_R/main/scripts/admin-merge.sh"
chmod +x "$WT_R/main/scripts/rail-run.sh" "$WT_R/main/scripts/admin-merge.sh" "$WT_R/flat/scripts/rail-run.sh" "$WT_R/corrupt/scripts/rail-run.sh"
cp "$WT_R/main/scripts/admin-merge.sh" "$WT_R/flat/scripts/admin-merge.sh"
cp "$WT_R/main/scripts/admin-merge.sh" "$WT_R/corrupt/scripts/admin-merge.sh"
git -C "$WT_R/main" add scripts
git -C "$WT_R/main" commit -q -m init
git -C "$WT_R/main" worktree add -q -b feat/rr-linked "$WT_R/linked" HEAD
printf 'gitdir: /nonexistent/does-not-exist\n' > "$WT_R/corrupt/.git"
ln -s "$WT_R/linked/scripts/rail-run.sh" "$WT_R/flat/rr-link.sh"
# 1. linked worktree start refused exit 2 with no claim/run dir created
_o="$(RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" "$BASH_BIN" "$WT_R/linked/scripts/rail-run.sh" start 901 --repo fake/repo 2>&1)"; _rc=$?
assert_rc 2 "$_rc" "(#3567) linked rail-run.sh start refused exit 2"
assert_contains "$_o" "kind=linked" "(#3567) linked refusal names kind=linked"
if [ -z "$(find "$WT_R/state" -mindepth 1 2>/dev/null)" ]; then ok "(#3567) linked refusal created 0 claim/run dirs"
else bad "(#3567) linked refusal left state behind"; fi
# 2. symlink into linked worktree refused exit 2
_o="$(RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" "$BASH_BIN" "$WT_R/flat/rr-link.sh" start 902 --repo fake/repo 2>&1)"; _rc=$?
assert_rc 2 "$_rc" "(#3567) flat symlink into linked rail-run.sh refused exit 2"
# 3. flat rail-run.sh with linked RAIL_RUN_RAIL refused exit 2
_o="$(RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" RAIL_RUN_RAIL="$WT_R/linked/scripts/admin-merge.sh" "$BASH_BIN" "$WT_R/flat/scripts/rail-run.sh" start 903 --repo fake/repo 2>&1)"; _rc=$?
assert_rc 2 "$_rc" "(#3567) flat rail-run.sh refuses linked RAIL_RUN_RAIL (exit 2)"
assert_contains "$_o" "kind=linked" "(#3567) linked RAIL_RUN_RAIL refusal names kind=linked"
# 4. tampered $rd/rail pointing to linked worktree in __exec writes rc=2 atomically so status reports refused (20)
_trd="$WT_R/state/fake-repo/pr-904/run-tampered"
mkdir -p "$_trd"
printf '%s\n' "$WT_R/linked/scripts/admin-merge.sh" > "$_trd/rail"
printf '%s\n' "fake/repo" > "$_trd/slug"
printf '%s\n' "github.com" > "$_trd/host"
printf '%s\n' "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" > "$_trd/head"
: > "$_trd/log"
RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" "$BASH_BIN" "$WT_R/flat/scripts/rail-run.sh" __exec "$_trd" >/dev/null 2>&1; _rc=$?
assert_rc 2 "$_rc" "(#3567) __exec refuses tampered linked \$rd/rail (exit 2)"
_rcc=""; IFS= read -r _rcc < "$_trd/rc" || true
assert_rc 2 "${_rcc:-missing}" "(#3567) __exec writes 2 atomically to \$rd/rc"
assert_contains "$(cat "$_trd/log")" "refusing __exec of untrusted rail" "(#3567) __exec logs refusal to \$rd/log"
_st="$(GH_MODE=open RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" "$BASH_BIN" "$WT_R/flat/scripts/rail-run.sh" status 904 --repo fake/repo --run run-tampered 2>&1)"; _src=$?
assert_rc 20 "$_src" "(#3567) status after refused __exec reports exit 20 (refused, not gone-without-verdict)"
assert_state "$_st" "refused" "(#3567) status state is refused"
# 5. corrupt parent .git classifies unknown and refuses exit 2
_o="$(RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" "$BASH_BIN" "$WT_R/corrupt/scripts/rail-run.sh" start 905 --repo fake/repo 2>&1)"; _rc=$?
assert_rc 2 "$_rc" "(#3567) corrupt parent .git rail-run.sh start refused exit 2"
assert_contains "$_o" "kind=unknown" "(#3567) corrupt parent .git reports kind=unknown (never flat)"
# 6. canonical parity with lane-merge.sh:_lm_tree_kind (main, linked, flat, corrupt $d/.git file)
#    plus stricter independent assertion for corrupt parent .git (unknown vs flat)
_lm_fn="$(awk '/^_lm_tree_kind\(\)/{f=1} f{print} f && /^\}$/{exit}' "$SCRIPT_DIR/orchestrator-harness/lane-merge.sh")"
_bad_root="$WT_R/bad-dotgit"; mkdir -p "$_bad_root"; printf 'not a gitdir\n' > "$_bad_root/.git"
for _case_d in "$WT_R/main" "$WT_R/linked" "$WT_R/flat" "$_bad_root"; do
  _wt_k="$(wt_tree_kind "$_case_d")"
  _lm_k="$(bash -c "$_lm_fn; _lm_tree_kind \"\$1\"" _ "$_case_d")"
  if [ "$_wt_k" = "$_lm_k" ]; then ok "(#3567) parity vs _lm_tree_kind on $(basename "$_case_d") ($_wt_k)"
  else bad "(#3567) parity drift on $_case_d: wt=$_wt_k lm=$_lm_k"; fi
done
if [ "$(wt_tree_kind "$WT_R/corrupt/scripts")" = "unknown" ]; then ok "(#3567) wt_tree_kind catches corrupt parent .git subdir as unknown"
else bad "(#3567) wt_tree_kind missed corrupt parent .git subdir"; fi
# 7. flat renamed symlink launcher (different dir + basename) still spawns __exec via $SELF_REAL
mkdir -p "$WT_R/alias"
ln -s "$WT_R/flat/scripts/rail-run.sh" "$WT_R/alias/rr"
_o="$(GH_MODE=open RAIL_RUN_DIR="$WT_R/state" RAIL_RUN_GH="$T/bin/gh" "$BASH_BIN" "$WT_R/alias/rr" start 906 --repo fake/repo 2>&1)"; _rc=$?
assert_rc 0 "$_rc" "(#3567) flat renamed symlink launcher starts cleanly via SELF_REAL"

printf '\n=== %d passed, %d failed ===\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
