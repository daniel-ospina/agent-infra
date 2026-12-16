#!/usr/bin/env bash
# nonblocking-dispatch.test.sh — a dispatch that lands its files but starts no lane must FAIL LOUDLY.
#
# ⛔ THE DEFECT (measured on pi-cell-1, 2026-10-31). The dispatcher printed
#     launched <name> pid=<n> branch=<b> cap=3000s
# for a lane that never existed: the brief and launcher files were written, a transport round-trip
# timed out at `chmod +x`, and `ps` on the box showed 0 `pi` processes while a beat reported
# "dispatched". The exit status was 0 in both cases — a dispatch and a non-dispatch were
# indistinguishable to every caller.
#
# Every assertion here is BEHAVIOURAL: the REAL shipped script runs against a stubbed `$O`
# (`spawn-gate.sh` provides `run_agent`, `brief-gate.sh` admits), so the arms drive the launch path
# itself rather than grepping it.
#
#   T1  the worker exits immediately (a refusal / a `pi` that cannot start) → NOT STARTED + rc 75
#   T2  the worker stays alive                                          → launched + rc 0
#   T3  T1's failure NAMES the cell-side state (pid, log, bytes, last log line)
#   T4  no dispatch-log row is written for a failed launch (a row is a claim a lane started)
#   T5  the successful path still writes its row (the assertion must not eat the record)
#
# Hermetic: no network, no gh, no pi. Run: bash nonblocking-dispatch.test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DISPATCH="$HERE/nonblocking-dispatch.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/nonblocking-dispatch-test.XXXXXX")"
mkdir -p "$TMP/home" "$TMP/tmp"
HOME="$TMP/home"; TMPDIR="$TMP/tmp"; export HOME TMPDIR
# Isolate the suite from the caller's controller/harness env: the product legitimately prefers
# O_WORK over O, so a fixture that sets only O would otherwise execute the caller's live harness.
for _v in $(compgen -e 2>/dev/null | grep -E '^(GIT_|O_WORK$|ENV_FILE$|RECV_HARNESS_DIR$|AGENT_INFRA_PATH$|CELL_HOME$|REPO$|CLAIM_REPO$|WORKTREE$|GH_REPO$|LANE_REGISTRY_REPO$|HARNESS_REPO$|BRIEF_GATE_CALLER$)' 2>/dev/null || true); do
  unset "$_v"
done
# A competing temporary controller that would be selected if any fixture invocation inherited O_WORK.
COMPETING_CONTROLLER="$TMP/competing-controller"
mkdir -p "$COMPETING_CONTROLLER"
cat > "$COMPETING_CONTROLLER/spawn-gate.sh" <<EOF
printf 'SELECTED\\n' > "$COMPETING_CONTROLLER/marker"
echo "[competing-controller] selected" >&2
exit 78
EOF
O_WORK="$COMPETING_CONTROLLER"; export O_WORK
PIDS=()
cleanup() {
  local p
  for p in ${PIDS[@]+"${PIDS[@]}"}; do kill -9 "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT
PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }

[ -f "$DISPATCH" ] || { echo "❌ no dispatcher at $DISPATCH"; exit 1; }
command -v git >/dev/null || { echo "❌ git required"; exit 1; }

WT="$TMP/wt"; mkdir -p "$WT"
git -C "$WT" init -q 2>/dev/null || { echo "❌ cannot init a fixture worktree"; exit 1; }
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init 2>/dev/null

# Run the dispatcher against ONE fixture root, scrubbing inherited controller settings.
run_dispatch() { # <O> <settle> <args…>
  local _o="$1" _settle="$2"; shift 2
  env -u ENV_FILE -u RECV_HARNESS_DIR -u AGENT_INFRA_PATH -u CELL_HOME \
      -u REPO -u CLAIM_REPO -u WORKTREE -u GH_REPO \
      -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE \
      HOME="$HOME" TMPDIR="$TMPDIR" O="$_o" O_WORK="$_o" NB_START_SETTLE="$_settle" \
      bash "$DISPATCH" "$@"
}

ledger_rows() { # <path> → row count; absent=0, existing-unreadable=UNREADABLE
  local p="$1" n
  [ -e "$p" ] || { printf '0'; return 0; }
  [ -f "$p" ] && [ -r "$p" ] || { printf 'UNREADABLE'; return 0; }
  n="$(wc -l < "$p" 2>/dev/null | tr -d ' ')" || n=""
  case "$n" in ''|*[!0-9]*) printf 'UNREADABLE' ;; *) printf '%s' "$n" ;; esac
  return 0
}

# ── the stub $O: the SHIPPED script's own resolvers find these first ──────────────────────────────
mkO() { # mkO <dir> <run_agent-body>
  local o="$1" body="$2"
  mkdir -p "$o"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$o/brief-gate.sh"
  printf '#!/usr/bin/env bash\ncase "$1" in --section) echo "RESEARCH FIRST: INTERNAL: stub" ;; esac\nexit 0\n' > "$o/reviewer-preflight.sh"
  printf '%s\n' \
    'brief_gate_lib() { printf "%s/brief-gate.sh" "$O"; }' \
    'brief_gate_run() { return 0; }' \
    'brief_gate_role() { printf worker; }' \
    "run_agent() { $body; }" > "$o/spawn-gate.sh"
  printf '%s\n' 'apply_gate_policy() { GP_MODE=bypassed; }' > "$o/gate-policy.sh"
}

BRIEF="$TMP/brief.md"; printf 'do the thing\n' > "$BRIEF"

echo "T1 — a worker that exits immediately is NOT a dispatch"
O1="$TMP/o1"; mkO "$O1" 'echo "[stub] refusing to start" >> "$2"; return 1'
out1="$(run_dispatch "$O1" 4 t1 "$WT" "$BRIEF" 30 2>&1)"; rc1=$?
if [ "$rc1" = 75 ]; then ok "exit 75 on a launch that started nothing (got $rc1)"; else bad "expected exit 75, got $rc1: $out1"; fi
case "$out1" in *"launched t1"*) bad "still printed the false success 'launched t1'";; *) ok "no 'launched' line for a dead worker";; esac
case "$out1" in *"FAILED EARLY"*) ok "says FAILED EARLY (started then died, rc=1)";; *) bad "does not say FAILED EARLY: $out1";; esac
case "$out1" in *"NOT STARTED"*) bad "calls a worker that RAN 'NOT STARTED' (the re-dispatch trap)";; *) ok "does not claim 'nothing started' about a worker that exited";; esac

echo "T1b — a proxy that vanishes with NO exit status is NOT STARTED"
O1B="$TMP/o1b"; mkO "$O1B" 'exec true'
out1b="$(run_dispatch "$O1B" 4 t1b "$WT" "$BRIEF" 30 2>&1)"; rc1b=$?
if [ "$rc1b" = 75 ]; then ok "exit 75 when the worker vanished without an rc (got $rc1b)"; else bad "expected exit 75, got $rc1b: $out1b"; fi
case "$out1b" in *"NOT STARTED"*) ok "says NOT STARTED when nothing can be run at all";; *) bad "does not say NOT STARTED: $out1b";; esac

echo "T6 — a worker that STARTS AND FINISHES cleanly is not a failed launch (review P1)"
O6="$TMP/o6"; mkO "$O6" 'echo "[stub] lane ran and finished" >> "$2"; return 0'
out6="$(run_dispatch "$O6" 3 t6 "$WT" "$BRIEF" 30 2>&1)"; rc6=$?
if [ "$rc6" = 0 ]; then ok "exit 0 for a clean early finish"; else bad "a completed worker must not fail the dispatch (rc=$rc6: $out6)"; fi
case "$out6" in *"finished early"*) ok "names the early finish";; *) bad "does not name the early finish: $out6";; esac
case "$out6" in *"NOT STARTED"*) bad "reported a worker that RAN as NOT STARTED";; *) ok "does not misreport it as never-started";; esac
rows6="$(ledger_rows "$O6/bg/dispatch-log.tsv")"
case "$rows6" in UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *[!0-9]*|'') bad "dispatch ledger row count is malformed: '$rows6'" ;; *) if [ "$rows6" -ge 1 ]; then ok "records the row (the work happened)"; else bad "no dispatch-log row for a completed worker"; fi ;; esac

echo "T7 — rc=0 with an EMPTY log is still not a dispatch (round-2 review, P1)"
O7="$TMP/o7"; mkO "$O7" 'return 0'
out7="$(run_dispatch "$O7" 2 t7 "$WT" "$BRIEF" 30 2>&1)"; rc7=$?
if [ "$rc7" = 75 ]; then ok "exit 75 when the worker returned 0 and wrote nothing"; else bad "expected 75, got $rc7: $out7"; fi
case "$out7" in *"NOT STARTED"*) ok "says NOT STARTED for a silent rc=0";; *) bad "does not say NOT STARTED: $out7";; esac
rows7="$(ledger_rows "$O7/bg/dispatch-log.tsv")"
case "$rows7" in 0) ok "no dispatch-log row minted" ;; UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *) bad "$rows7 row(s) minted for a silent rc=0" ;; esac

echo "T3 — the failure names the CELL-SIDE state"
for needle in "pid=" "rc=" "log=" "bytes" "last log line"; do
  case "$out1" in *"$needle"*) ok "names $needle";; *) bad "failure does not name $needle: $out1";; esac
done
case "$out1" in *"refusing to start"*) ok "quotes the worker's own last log line";; *) bad "does not surface the worker's log: $out1";; esac

echo "T4 — a failed launch writes NO dispatch-log row"
rows1="$(ledger_rows "$O1/bg/dispatch-log.tsv")"
case "$rows1" in 0) ok "0 rows recorded for the failed launch" ;; UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *) bad "$rows1 row(s) recorded for a launch that started nothing" ;; esac

echo "T2 — a worker that stays alive IS a dispatch"
O2="$TMP/o2"; mkO "$O2" 'echo "[stub] lane up" >> "$2"; sleep 60'
out2="$(run_dispatch "$O2" 4 t2 "$WT" "$BRIEF" 30 2>&1)"; rc2=$?
# reap the fixture worker first, so the suite cannot leak it (fixture-hermetic.sh's rule)
pid2="$(cat "$O2/bg/t2.pid" 2>/dev/null || echo)"
[ -n "$pid2" ] && PIDS+=("$pid2")
if [ "$rc2" = 0 ]; then ok "exit 0 for a live worker"; else bad "expected exit 0, got $rc2: $out2"; fi
case "$out2" in *"launched t2"*) ok "prints 'launched t2'";; *) bad "missing 'launched' line: $out2";; esac
if [ -n "$pid2" ] && kill -0 "$pid2" 2>/dev/null; then ok "the asserted pid is a LIVE process (pid=$pid2)"; else bad "pid '$pid2' is not alive after a claimed launch"; fi

echo "T5 — the successful path still records its dispatch"
rows2="$(ledger_rows "$O2/bg/dispatch-log.tsv")"
case "$rows2" in UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *[!0-9]*|'') bad "dispatch ledger row count is malformed: '$rows2'" ;; *) if [ "$rows2" -ge 1 ]; then ok "dispatch-log row written for the live launch"; else bad "no dispatch-log row for a live launch"; fi ;; esac

echo "T8 — TERM teardown records .end (signal=TERM) before .rc while HUP stays ignored (#2833 Track 1)"
O8="$TMP/o8"; mkO "$O8" 'echo "[stub] lane up" >> "$2"; sleep 60 & sp=$!; wait "$sp"'
out8="$(run_dispatch "$O8" 4 t8 "$WT" "$BRIEF" 30 2>&1)"; rc8=$?
pid8="$(cat "$O8/bg/t8.pid" 2>/dev/null || echo)"
[ -n "$pid8" ] && PIDS+=("$pid8")
if [ "$rc8" = 0 ] && [ -n "$pid8" ]; then
  kill -HUP "$pid8" 2>/dev/null || true
  sleep 0.3
  if kill -0 "$pid8" 2>/dev/null; then ok "HUP ignored: worker survives SIGHUP (trap '' HUP preserved)"; else bad "worker died on SIGHUP"; fi
  kill -TERM "$pid8" 2>/dev/null || true
  for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -s "$O8/bg/t8.rc" ] && break
    sleep 0.1
  done
  rc8_val="$(cat "$O8/bg/t8.rc" 2>/dev/null || echo)"
  end8="$(cat "$O8/bg/t8.end" 2>/dev/null || echo)"
  st8="$(run_dispatch "$O8" 4 --status t8 2>&1)"
  if [ "$rc8_val" = "143" ]; then ok "TERM recorded .rc=143"; else bad "expected .rc=143, got '$rc8_val'"; fi
  case "$end8" in *"signal=TERM"*) ok "TERM recorded signal=TERM in .end";; *) bad ".end missing signal=TERM: $end8";; esac
  case "$st8" in *"end: signal=TERM"*) ok "--status surfaces end: signal=TERM even when tree/rescue empty";; *) bad "--status missing signal=TERM: $st8";; esac
else
  bad "T8 worker failed to start (rc=$rc8 pid=$pid8): $out8"
fi

echo "T9 — ledger_rows distinguishes absent, unreadable, and readable ledgers without shell diagnostics"
T9DIR="$TMP/ledger-rows"; mkdir -p "$T9DIR"
_t9abs="$(ledger_rows "$T9DIR/absent.tsv" 2>"$T9DIR/absent.err")"
if [ "$_t9abs" = "0" ] && [ ! -s "$T9DIR/absent.err" ]; then
  ok "an absent ledger reads as 0 rows with no shell diagnostic"
else
  bad "absent ledger read '$_t9abs' (stderr: '$(cat "$T9DIR/absent.err" 2>/dev/null)')"
fi
_t9dir="$T9DIR/is-a-dir"; mkdir -p "$_t9dir"
_t9unr="$(ledger_rows "$_t9dir" 2>"$T9DIR/unreadable.err")"
if [ "$_t9unr" = "UNREADABLE" ] && [ ! -s "$T9DIR/unreadable.err" ]; then
  ok "an existing unreadable ledger is reported as UNREADABLE, never read as 0 rows"
else
  bad "unreadable existing ledger read '$_t9unr' (stderr: '$(cat "$T9DIR/unreadable.err" 2>/dev/null)')"
fi
printf 'a\nb\n' > "$T9DIR/readable.tsv"
_t9rd="$(ledger_rows "$T9DIR/readable.tsv" 2>"$T9DIR/readable.err")"
if [ "$_t9rd" = "2" ] && [ ! -s "$T9DIR/readable.err" ]; then
  ok "a readable ledger returns its exact row count"
else
  bad "readable ledger read '$_t9rd' (stderr: '$(cat "$T9DIR/readable.err" 2>/dev/null)')"
fi

echo "I1 — the existing dispatcher cases never selected the competing ambient controller"
if [ ! -e "$COMPETING_CONTROLLER/marker" ]; then
  ok "fixture-only dispatch: the competing ambient controller's marker is untouched"
else
  bad "the competing ambient controller WAS executed — O_WORK leaked past the fixture"
fi

echo
echo "── $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
