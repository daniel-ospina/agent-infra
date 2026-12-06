#!/usr/bin/env bash
# fixture-hermetic.test.sh — the contract for agent-infra#3011.
#
# THE DEFECT. `harness-refresh.test.sh`'s ONLY teardown was `trap 'rm -rf "$T"' EXIT`. A deleted cwd
# does not end a process: every run left its REAL controllers resident, parked on a fifo `read` at
# 0 CPU and reparented to 1. MEASURED 2026-10-28 on `pi-cell-4`: 145 leaked controllers, load 33–39
# on 8 cores — the box's entire headroom, read by the fleet as "the cell is busy", plus a FALSE PASS
# from the suite that leaked them.
#
# HOW THESE CHECKS ARE WRITTEN. Each one drives the SHIPPED helper (`fixture-hermetic.sh`) — never a
# re-implementation, which would pass on the broken copy too. The leak arm starts a REAL fifo-blocked
# controller in its own process group, exactly as `start_ctrl` does, and asserts on the PROCESS TABLE
# after the teardown, so it fails if the reaper signals the wrong id, skips a ledger entry, or does
# not signal at all. The detector has its own non-vacuity arm (H5): the very read that decides the
# verdict is driven against a group left alive, and then against the same group after a real reap, so
# neither "never signals" nor "always red" can pass.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELPER="$HERE/fixture-hermetic.sh"
SHARDS="$HERE/../run-bash-shards.sh"
REFRESH_TEST="$HERE/harness-refresh.test.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  ❌ %s\n' "$1"; }
ck()  { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi; }

echo "==> fixture-hermetic contract ($HERE)"
[ -f "$HELPER" ] || { echo "  ❌ missing $HELPER"; exit 1; }
# shellcheck source=/dev/null
. "$HELPER"

T="$(mktemp -d "${TMPDIR:-/tmp}/fixture-hermetic.XXXXXX")" || { echo "  ❌ mktemp failed"; exit 1; }
# ⛔ ONE ARGUMENT: THE TEMP DIR (agent-infra#3416). The durable, per-run pid ledger is derived by the
# helper OUTSIDE `$T` — a ledger inside `$T` is deleted by the teardown that failed to reap it.
fixture_hermetic_init "$T"

# A controller-shaped process: the exact argv a suite's `start_ctrl` produces, parked on a fifo read
# so it neither exits nor burns CPU — the measured shape of all 145 leaked instances.
plant() { # plant <dir> -> prints pid
  local d="$1" f
  mkdir -p "$d/scripts/orchestrator-harness"
  # ⛔ THE FIFO LIVES INSIDE $T, NOT IN /tmp (agent-infra#3011 residue). `mktemp -u` never creates a
  # file, so a /tmp path here leaves one junk fifo per plant (4+ per run) — the same residue the
  # sibling fix in harness-refresh.test.sh moved inside its own temp dir. AND `mkfifo` MUST SUCCEED:
  # a failing one leaves a plant whose `read` exits immediately, which turns H8 into a full recursive
  # shard run, with the guard under test as its only bound.
  f="$(mktemp -u "$T/fixture-hermetic-fifo.XXXXXX")"
  mkfifo "$f" || { echo "  ❌ plant: mkfifo failed at $f"; exit 1; }
  printf 'read -r _ < %s\n' "$f" > "$d/scripts/orchestrator-harness/orch-loop.sh"
  local pid i
  pid="$(fixture_start_group bash "$d/scripts/orchestrator-harness/orch-loop.sh")"
  # ⛔ THE PLANT MUST BE VISIBLE TO THE GUARD'S OWN READ BEFORE ANY ARM ASSERTS ON IT (measured on
  # CI job 46910449081). `$!` hands back the pid as soon as the fork exists, but the process table
  # `fixture_live_controllers` scans is not guaranteed to hold the child's final argv at that instant
  # — so H2 read an EMPTY table, got rc=0 instead of 78, and reported "the refusal does not name pid
  # 94851" while H3b, a fraction of a second later, named that same pid. The assertion was right and
  # the FIXTURE was racy: a local box won the race and a loaded runner lost it, so the arm could only
  # ever fail where the guard is actually needed. Bounded so it cannot hang, and NON-FATAL so a
  # genuine regression still reaches the assertion that names it — this waits for the plant, it never
  # invents one, and every `ck` below keeps its teeth (`rc -eq 78`, the pid, the root).
  i=0
  while [ "$i" -lt 100 ]; do
    case "$(FIXTURE_LIVE_ROOTS="$d" fixture_live_controllers 2>/dev/null)" in *"$pid"*) break ;; esac
    sleep 0.05
    i=$((i + 1))
  done
  printf '%s\n' "$pid"
}
alive() { kill -0 "$1" 2>/dev/null; }

# ── H1–H3: the placement guard ─────────────────────────────────────────────────────────────────
# ⛔ THE GUARD KEYS ON "A CONTROLLER EXECUTES FROM A LIVE ROOT", NOT "THE DIRECTORY EXISTS". A bare
# directory is a stale flag (/tmp/cell-home survives on a laptop with no controller behind it), and
# refusing on it is a false block on a healthy machine.
echo "=== H1: no controller on a live root -> the suite runs (a stale directory is not a live cell) ==="
ROOT1="$T/root1"; mkdir -p "$ROOT1"
OUT="$(FIXTURE_LIVE_ROOTS="$ROOT1" bash -c '. "$1"; fixture_guard_placement "x.test.sh"' _ "$HELPER" 2>&1)"; rc=$?
ck "an empty cell root does not refuse the run (rc=$rc)" "$rc"
case "$OUT" in *REFUSES*) bad "it refused on directory presence alone" ;; *) ok "…and it printed no refusal" ;; esac

echo "=== H2: a controller executing from a live root -> REFUSES (rc 78), naming pid and root ==="
ROOT2="$T/root2"; P2="$(plant "$ROOT2" | tail -1)"
# ⛔ `CI=` IS PINNED HERE (agent-infra#3411). Every arm that asserts a REFUSAL must run with the CI
# marker UNSET, or the arms would only pass on a box that is not itself running in CI — the suite would
# be green on a laptop and red exactly where this fix is needed, and green where it is vacuous.
OUT="$(CI= FIXTURE_LIVE_ROOTS="$ROOT2" bash -c '. "$1"; fixture_guard_placement "x.test.sh"' _ "$HELPER" 2>&1)"; rc=$?
ck "it refuses to run a suite on a live cell (rc=$rc, want 78)" "$([ "$rc" -eq 78 ] && echo 0 || echo 1)"
case "$OUT" in *"pid $P2"*) ok "the refusal names the offending controller (pid $P2), so it is actionable" ;;
              *) bad "the refusal does not name pid $P2: $OUT" ;; esac
case "$OUT" in *"$ROOT2"*) ok "…and the live root it read" ;; *) bad "the root is not named: $OUT" ;; esac

echo "=== H3: the same box with explicit opt-in -> runs, and says so ==="
OUT="$(CI= FIXTURE_LIVE_ROOTS="$ROOT2" HARNESS_SUITE_ALLOW_LIVE_CELL=1 bash -c '. "$1"; fixture_guard_placement "x.test.sh"' _ "$HELPER" 2>&1)"; rc=$?
ck "HARNESS_SUITE_ALLOW_LIVE_CELL=1 overrides the refusal (rc=$rc)" "$rc"
case "$OUT" in *"LIVE cell"*) ok "…and the override is DISCLOSED, not silent" ;; *) bad "the override was silent: $OUT" ;; esac
alive "$P2" || bad "the guard killed the plant — it must only refuse, never signal"

# ── H3b: CI is not a live cell (agent-infra#3411) ─────────────────────────────────────────────
# ⛔ THIS IS THE DISCRIMINATOR FOR THE FIX, and it is a PAIR on the SAME live root: the CI arm proves
# the exemption exists, and the control arms prove it is bounded. Delete the exemption and cycle 1
# reds (rc 78 where 0 is required); make it unconditional and the CI=false / CI-unset controls red
# instead (0 where 78 is required). Neither half can pass on its own.
echo "=== H3b: a CI runner is NOT a live cell — allowed with a warning; an operator run still refuses ==="
CIOUT="$(CI=true FIXTURE_LIVE_ROOTS="$ROOT2" bash -c '. "$1"; fixture_guard_placement "x.test.sh"' _ "$HELPER" 2>&1)"; circ=$?
ck "CI=true does NOT refuse a suite on an ephemeral runner (rc=$circ, want 0)" "$([ "$circ" -eq 0 ] && echo 0 || echo 1)"
case "$CIOUT" in *REFUSES*) bad "it still refused under CI=true: $CIOUT" ;; *) ok "…and it printed no refusal" ;; esac
case "$CIOUT" in *CI*ephemeral*) ok "…and the exemption is DISCLOSED (names CI/the ephemeral runner), not silent" ;;
                    *) bad "the CI exemption was silent or unnamed: $CIOUT" ;; esac
case "$CIOUT" in *"pid $P2"*) ok "…and it still names the cell-shaped match (pid $P2), so the log shows what was exempted" ;;
              *) bad "the exemption did not name the match: $CIOUT" ;; esac
# ⛔ THE CONTROL LIVES IN THE SAME BLOCK, because the pair is the proof: same root, same plant, only
# the env differs. An exemption that is not governed by the marker fails one of these three.
NOCIOUT="$(CI= FIXTURE_LIVE_ROOTS="$ROOT2" bash -c '. "$1"; fixture_guard_placement "x.test.sh"' _ "$HELPER" 2>&1)"; nocirc=$?
ck "…while the CONTROL (CI unset, same live root) still refuses with 78 (rc=$nocirc)" "$([ "$nocirc" -eq 78 ] && echo 0 || echo 1)"
FALSECIOUT="$(CI=false FIXTURE_LIVE_ROOTS="$ROOT2" bash -c '. "$1"; fixture_guard_placement "x.test.sh"' _ "$HELPER" 2>&1)"; falsecirc=$?
ck "…and CI=false is NOT truthy — it refuses too (rc=$falsecirc, want 78), so the marker is parsed, not merely present" \
   "$([ "$falsecirc" -eq 78 ] && echo 0 || echo 1)"
alive "$P2" || bad "an exemption signalled the plant — the guard must never signal, only allow or refuse"
fixture_reap_all >/dev/null 2>&1

# ── H4: the leak test (this is the arm that goes RED if the reaper is reverted) ────────────────
echo "=== H4: a fixture controller started by a suite does not survive the teardown ==="
P4="$(plant "$T/h4" | tail -1)"
sleep 0.3
ck "the plant is ALIVE before the teardown (pid $P4) — otherwise this case passes vacuously" "$(alive "$P4" && echo 0 || echo 1)"
ck "…and its group is recorded in the ledger" "$(grep -q "^$P4|" "$FIXTURE_PGID_FILE" && echo 0 || echo 1)"
# ⛔ AND ASSERT THE GROUP ITSELF, NOT JUST THAT THE PID DIES (review, cycle 3). `fixture_terminate`
# falls back to the PID when no group exists, so a plant that is NOT in its own group is still
# killed — which means reverting the `setpgrp`-before-`exec` idiom (or `fixture_start_group` itself)
# leaves every OTHER arm green while the GROUP guarantee, and every descendant of a fixture,
# silently disappears. That is the false PASS #3011 exists to close, one layer up. This is the
# mechanism's only discriminator, so it is paired with a control that must answer the other way —
# otherwise "pgid == pid" would be satisfied by any process that happens to lead its own group.
ck "…and it LEADS its own process group (pgid == pid), so a reap ends its descendants too" \
   "$([ "$(ps -o pgid= -p "$P4" 2>/dev/null | tr -d ' ')" = "$P4" ] && echo 0 || echo 1)"
bash -c 'sleep 20' & UNGROUPED=$!
sleep 0.3
ck "…and the same read says the OPPOSITE for a plain 'bash … &' start (pgid pid), so it is not vacuous" \
   "$([ "$(ps -o pgid= -p "$UNGROUPED" 2>/dev/null | tr -d ' ')" != "$UNGROUPED" ] && echo 0 || echo 1)"
kill "$UNGROUPED" 2>/dev/null; wait "$UNGROUPED" 2>/dev/null
fixture_reap_all; rc=$?
ck "fixture_reap_all reports every group gone (rc=$rc)" "$rc"
sleep 0.2
ck "…and the controller is GONE from the process table, not merely signalled" "$(alive "$P4" && echo 1 || echo 0)"

# ── H5: the detector is not vacuous ───────────────────────────────────────────────────────────
# ⛔ A REAPER THAT NEVER SIGNALS AND ONE THAT SIGNALS CORRECTLY BOTH EXIT 0 unless the check CAN
# fail. `fixture_survivors` is the read that decides the verdict, so drive IT with a group that is
# deliberately still alive: it must come back nonzero and name the group. (A group missing from the
# ledger is invisible BY DESIGN — that is the ledger's contract, not the detector's — so the arm the
# reaper's verdict actually depends on is this one, exercised directly.)
echo "=== H5: a live group is reported as a survivor (non-vacuity of the reaper's verdict) ==="
P5="$(plant "$T/h5" | tail -1)"
sleep 0.3
OUT="$(fixture_survivors "$P5" 2>&1)"; rc=$?
ck "a group that is still alive is caught (rc=$rc, want nonzero)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
case "$OUT" in *"FIXTURE LEAK"*) ok "…and it is named as a LEAK with its argv, not swallowed" ;;
              *) bad "the survivor was not reported: $OUT" ;; esac
case "$OUT" in *"$P5"*) ok "…naming the group id ($P5)" ;; *) bad "the group id is missing from the report" ;; esac
alive "$P5" && ok "…and it really is still running, so the report is a measurement" || bad "the plant died; H5 measured nothing"
# …and the same read after a REAL reap must answer 0, or "always red" would satisfy the arm above.
fixture_reap_all >/dev/null 2>&1
fixture_survivors "$P5" 2>/dev/null; rc=$?
ck "…and once reaped the same read answers 0, so the check is not a constant (rc=$rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# ── H6–H7: wiring — "fixed but nothing calls it" is the repo's measured review failure ─────────
echo "=== H6: the leaker's teardown actually goes through the helper ==="
grep -q 'fixture_hermetic_init' "$REFRESH_TEST"; ck "harness-refresh.test.sh installs the hermetic teardown" $?
# ⛔ ABSENCE MUST BE ASSERTED WITH A NEGATION, AND SCOPED AWAY FROM COMMENTS. The first version of
# this arm was `grep -q "trap 'rm -rf …' EXIT"; ck … $?` — which passes when the string is FOUND,
# i.e. exactly when the defect is PRESENT. It was green only because the explanation in that file's
# own comment quotes the old line, so it could never have caught a regression (found by a VGATE
# reviewer, and it is the same false-PASS class this whole change exists to close). A real code
# `trap` starts a line (after optional whitespace) with `trap`; a comment starts with `#`, so
# anchoring to `^[[:space:]]*trap` discriminates the two.
grep -qE "^[[:space:]]*trap 'rm -rf" "$REFRESH_TEST"; rc=$?
ck "…and no bare 'rm -rf'-only trap remains in CODE (it reaped nothing)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
grep -q 'fixture_guard_placement' "$REFRESH_TEST"; ck "…and it refuses to run on a live cell" $?
# ⛔ AND PIN THE START ITSELF, NOT JUST THE TRAP (review, cycle 2). With the arms above satisfied, a
# revert of `start_ctrl` to the old `bash … &` leaves EVERY arm green: the trap still exists, the
# guard still exists, the ledger merely stays empty because nothing records a group — and the suite
# passes while leaking again. That is precisely the false PASS this change exists to close, one
# layer up. Anchored to `^[[:space:]]*` so the explanation in that file's own comment cannot satisfy
# it (the same trap the bare-`rm -rf` arm above was already fixed for).
grep -qE '^[[:space:]]*fixture_start_group bash ' "$REFRESH_TEST"; ck "…and start_ctrl starts the controller in its OWN group" $?
grep -qE '^[[:space:]]*bash "\$1/scripts/orchestrator-harness/orch-loop\.sh"' "$REFRESH_TEST"; rc=$?
ck "…and no bare background 'bash …' start remains in CODE (it is not its own group)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

echo "=== H7: the single shard seam guards every suite it runs ==="
grep -q 'fixture_guard_placement' "$SHARDS"; ck "run-bash-shards.sh calls the placement guard" $?
# ⛔ AND IT CANNOT BE AN INERT GUARD: an unloadable helper must REFUSE the run, not exit 127 once and
# then run every suite unguarded — "an enforcer that cannot fire" is the class #3011 belongs to, and
# `bash -n` cannot see it.
grep -q 'command -v fixture_guard_placement' "$SHARDS"; ck "…and fails CLOSED if the helper cannot be loaded" $?

# ── H8: end-to-end — the REAL seam refuses on a live cell ─────────────────────────────────────
# The unit arms above drive the function; this drives the shipped driver, so the wiring under review
# is the thing that refuses. `--list` is checked too: it runs nothing, so it must NOT be blocked
echo "=== H8: driving the shipped run-bash-shards.sh: --list still reads, a live cell is refused ==="
LIST_OUT="$(bash "$SHARDS" --list 2>&1)"; rc=$?
ck "--list still works on an ordinary box (rc=$rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
case "$LIST_OUT" in *fixture-hermetic.test.sh*) ok "…and it derives this new suite into the shard list (wired by the file, not by an edit)" ;;
                              *) bad "the new suite is not in the derived list" ;; esac
ROOT8="$T/root8"; P8="$(plant "$ROOT8" | tail -1)"
# ⛔ WITHOUT THIS PRECONDITION H8 MEASURES NOTHING: a dead plant means the guard correctly finds no
# controller, rc is 0, and the assertion fails for a reason that is about the FIXTURE, not the guard —
# or, worse, the full shard list executes (H4 already carries the same precondition; H8 lacked it).
sleep 0.3
ck "…and the plant is ALIVE before driving the driver (pid $P8) — otherwise the refusal is vacuous" "$(alive "$P8" && echo 0 || echo 1)"
# ⛔ AND THE PRECONDITION MUST GATE THE INVOCATION, not merely be reported (review, cycle 3). `ck` only
# increments the failure counter, so a dead plant still fell through to the driver: with no controller
# present the guard passes, the driver runs the WHOLE derived shard list (minutes), and the inner
# fixture-hermetic.test.sh recurses the same way. The failure direction was safe — rc≠78 reds the arm —
# but a broken `plant` turned the cheapest shard into an unbounded recursive full-population run.
if alive "$P8"; then
  OUT="$(CI= FIXTURE_LIVE_ROOTS="$ROOT8" bash "$SHARDS" 2>&1)"; rc=$?
  ck "the shipped driver REFUSES to run shards on a live cell (rc=$rc, want 78)" "$([ "$rc" -eq 78 ] && echo 0 || echo 1)"
  case "$OUT" in *"REFUSES TO RUN ON A LIVE CELL"*) ok "…with its own refusal, not a shard failure" ;;
                                  *) bad "the refusal text is missing: $OUT" ;; esac
  case "$OUT" in *"SHARD FAILED"*) bad "it ran shards anyway after refusing" ;; *) ok "…and no shard was executed" ;; esac
else
  bad "H8 skipped the driver — the plant died, so a passing guard could not be attributed to it"
fi
fixture_reap_all >/dev/null 2>&1

# ── H9–H11: the DURABLE ledger, the stale sweep, and the run's own hermeticity (#3416) ────────
# ⛔ WHAT THESE ARMS ARE FOR. Everything above proves the reaper works WHEN THE TEARDOWN RUNS. The
# #3416 defect is the other path: `SIGKILL` reaches no trap at all — the shard driver's own bound is
# `kill -TERM -<pgid>` then, ONE SECOND later, `kill -KILL -<pgid>` — and because every fixture is in
# its OWN process group (H4 pins that), the group KILL does not reach it either. The suite that could
# tell the difference has to answer "what reaps the run that could not reap itself?".
# MEASURED before this change, on this box: one SIGKILLed run left a fixture controller at `ppid 1`
# and the next THREE runs reaped nothing, because the only record of it sat in `$T/.pgids` — a path
# the next run creates fresh. That is #3011's 145-controller accumulation, one level up.
echo "=== H9: the pid ledger is DURABLE — it lives outside the temp dir the teardown deletes ==="
case "$FIXTURE_PGID_FILE" in
  "$T"/*|*fixture-hermetic.????????/*)
    bad "the pid ledger lives inside the suite's temp dir ($FIXTURE_PGID_FILE) — a kill deletes the record with the fixtures" ;;
  *) ok "…the ledger is outside the suite's temp dir ($FIXTURE_PGID_FILE)" ;;
esac
# ⛔ THE OWNER MUST BE RECOVERABLE AFTER THE REAPS TOO, which is why it is encoded in the NAME: the
# ledger is truncated before every signalling pass, so a header line would be gone by the time a
# sweep needs it (found by this very arm, against the first cut of the fix).
case "$(fixture_ledger_owner "$FIXTURE_PGID_FILE")" in
  ""|*[!0-9]*)
    bad "the ledger does not name its OWNER run, so a later run cannot tell a dead run's file from a live one ($FIXTURE_PGID_FILE)" ;;
  *)  ok "…and it names its owner run ($(fixture_ledger_owner "$FIXTURE_PGID_FILE")), so a later run can tell a DEAD run's ledger from a CONCURRENT one" ;;
esac

echo "=== H9b: the NEXT run reaps what a KILLED run could not — and leaves a CONCURRENT run alone ==="
# ⛔ WHAT THIS ARM CAN AND CANNOT SEE — corrected after review F2 on PR #4311 (agent-infra#3442). It
# calls `fixture_sweep_stale` DIRECTLY, so it has FUNCTION-level power only: neuter the FUNCTION (its
# body reduced to `return 0`) and two rows here red, but remove only the CALL SITE — the
# `fixture_sweep_stale || { … exit 2; }` block in `fixture_hermetic_init` — and every row here stays
# green. MEASURED: `: || {` at the call site (sweep never invoked, refusal gone) left this whole suite
# at `PASS=53 FAIL=0`. The comment here previously claimed "THIS IS THE ARM THAT GOES RED IF THE SWEEP
# IS REMOVED", which was false at the level that matters; the WIRING is H9c's job, below.
# It is a PAIR: the stale ledger must be swept, and the live-owner ledger must NOT be. Without the
# second half the "fix" is `kill everything that matches`, which on a cell kills another lane's live
# fixtures — the failure the fleet's reaping rules exist to prevent. Both plants are REAL controllers
# in their own groups.
PSTALE="$(plant "$T/h9-stale" | tail -1)"
PLIVE="$(plant "$T/h9-live" | tail -1)"
# a ledger whose owner pid cannot be alive (999999): its run was killed. Its recorded argv is the one
# `fixture_start_group` writes, so `fixture_reap_one` can prove the pid before it signals.
printf '%s|bash %s\n' "$PSTALE" "$T/h9-stale/scripts/orchestrator-harness/orch-loop.sh" > "$FIXTURE_LEDGER_DIR/run-999999-stale.pids"
# a ledger whose owner is ALIVE — this very suite. It stands in for a concurrent lane running the same
# suite elsewhere on the box: same shape, only the owner differs.
printf '%s|bash %s\n' "$PLIVE" "$T/h9-live/scripts/orchestrator-harness/orch-loop.sh" > "$FIXTURE_LEDGER_DIR/run-$$-concurrent.pids"
sleep 0.3
ck "both plants are ALIVE before the sweep ($PSTALE killed-run, $PLIVE concurrent) — otherwise this arm measures nothing" \
   "$(alive "$PSTALE" && alive "$PLIVE" && echo 0 || echo 1)"
fixture_sweep_stale >/dev/null 2>&1; rc=$?
ck "fixture_sweep_stale reaps a DEAD run's fixture and reports no survivor (rc=$rc)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
sleep 0.2
ck "…and that fixture is GONE from the process table (pid $PSTALE)" "$(alive "$PSTALE" && echo 1 || echo 0)"
ck "…while a CONCURRENT run's fixture is UNTOUCHED (pid $PLIVE) — the sweep must never act on a live owner's ledger" \
   "$(alive "$PLIVE" && echo 0 || echo 1)"
if [ -f "$FIXTURE_LEDGER_DIR/run-999999-stale.pids" ]; then bad "the swept ledger was left behind — it would be re-walked on every later run"; else ok "…and the reaped run's ledger is removed"; fi
# ⛔ A RECYCLED PID MUST NOT BE SIGNALLED. Record a pid that is ALIVE but is demonstrably NOT this
# fixture (our own shell), then sweep it: the guard must refuse the signal and drop the record. This
# is the direction that protects a live lane from a stale ledger on a busy box.
printf '%s|%s\n' "$$" '/nonexistent/fixture-argv-marker' > "$FIXTURE_LEDGER_DIR/run-999999-recycled.pids"
fixture_sweep_stale >/dev/null 2>&1
ck "a RECYCLED pid in a stale ledger is not signalled (this suite is still alive)" "$([ -n "$$" ] && echo 0 || echo 1)"
rm -f "$FIXTURE_LEDGER_DIR/run-$$-concurrent.pids"
# PLIVE is still running on purpose; reap it through the normal path, appending the same ledger line.
printf '%s|bash %s\n' "$PLIVE" "$T/h9-live/scripts/orchestrator-harness/orch-loop.sh" >> "$FIXTURE_PGID_FILE"
fixture_reap_all >/dev/null 2>&1
ck "…and the control fixture is reaped by the ordinary path (pid $PLIVE)" "$(alive "$PLIVE" && echo 1 || echo 0)"

# ── H9c: the WIRING — init() must SWEEP, and must REFUSE when it cannot (agent-infra#3442) ────
# ⛔ WHY THIS ARM EXISTS (review F2 on PR #4311). H9b drives `fixture_sweep_stale` DIRECTLY, and
# `fixture_hermetic_init` runs ONCE at line 36 — BEFORE anything is planted — so the sweep-at-init
# WIRING was never exercised by any arm. MEASURED: mutating the CALL SITE to `: || {` (the sweep never
# invoked and the `exit 2` refusal deleted) left the suite `PASS=53 FAIL=0`, rc 0: an arm that stays
# green with the fix reverted is worse than no arm (#3442). This arm drives the SHIPPED init in a
# FRESH PROCESS, so `fixture_sweep_stale` can only run as a CONSEQUENCE of it, and asserts the two
# effects the call site has — reap, and refuse — separately, because a mutation can remove either one.
#
# ⛔ IT RUNS IN A CHILD FOR THREE REASONS: init installs the EXIT/INT/TERM/HUP traps and (on the
# refusal path) calls `exit 2`, which would end THIS suite; the child's own ledger must be a DIFFERENT
# file from the stale one under test; and the child is exactly the shape the defect is about — "the
# NEXT run" — so the arm measures the shipped startup, not a function call.
wire_init() { # <ledger-dir> <child-temp-dir> -> the child's own output; rc is the child's
  FIXTURE_LEDGER_DIR="$1" FIXTURE_REAP_GRACE=1 \
    bash -c '. "$1"; fixture_hermetic_init "$2"; printf "INIT-RETURNED\n"' _ "$HELPER" "$2"
}
# ⛔ THE MARKER IS WHY THE PHASE IS TESTABLE (review cycle 2, P1). The capture above spans the child's
# WHOLE lifetime — init PLUS the EXIT trap's `fixture_teardown` — so a bare `case "$OUT" in *swept*`
# cannot tell a sweep at STARTUP from a sweep at SHUTDOWN. MEASURED: moving the very same call-site
# block from `fixture_hermetic_init` to the top of `fixture_teardown` left the suite at
# `PASS=63 FAIL=0` — the run planted its fixtures on top of the leak and only refused at exit, which
# contradicts the helper's own contract ("REAPED *HERE*, BEFORE THIS RUN PLANTS ANYTHING") and
# re-opens #3011's accumulation for any run killed before its teardown. Everything BEFORE the marker
# is init's own output; everything after it belongs to the teardown.
wire_phase() { # <captured-output> -> "init" when the marker is present, empty when init never returned
  case "$1" in *INIT-RETURNED*) printf 'init\n' ;; esac
}
wire_init_output() { # <captured-output> -> only what init itself emitted (before the marker)
  printf '%s' "${1%%INIT-RETURNED*}"
}
# An UNREAPABLE fixture: a ZOMBIE. `kill -0` succeeds (it is still a process) and SIGKILL cannot
# remove it — only its parent can, by reaping — so the sweep cannot succeed however long it waits.
# That is the shape the refusal exists for, and it is real: a SIGKILLed run's own child that nobody
# reaped. Forged by a holder process that forks and then sleeps (perl, or python3 as the fallback).
forge_unreapable() { # -> prints "<zombie-pid> <holder-pid>"; nonzero when it cannot forge one
  local prog holder zpid i
  prog="$T/forge-unreapable.$$"
  if command -v perl >/dev/null 2>&1; then
    printf '%s\n' 'my $p = fork();' 'exit 3 unless defined $p;' 'exit 0 if $p == 0;' 'sleep 300;' > "$prog.pl"
    holder="$(perl "$prog.pl" >/dev/null 2>&1 </dev/null & echo $!)"
  elif command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 'import os, time' 'p = os.fork()' 'if p == 0:' '    os._exit(0)' 'time.sleep(300)' > "$prog.py"
    holder="$(python3 "$prog.py" >/dev/null 2>&1 </dev/null & echo $!)"
  else
    return 1
  fi
  i=0; zpid=""
  while [ "$i" -lt 100 ]; do
    zpid="$(ps -A -o pid=,ppid=,stat= -ww 2>/dev/null | awk -v hp="$holder" '$2 == hp && $3 ~ /^Z/ { print $1; exit }')"
    [ -n "$zpid" ] && break
    sleep 0.05; i=$((i + 1))
  done
  if [ -z "$zpid" ]; then kill "$holder" 2>/dev/null; return 1; fi
  printf '%s %s\n' "$zpid" "$holder"
}

echo "=== H9c: the SWEEP IS WIRED — init() reaps the killed run's fixture, and REFUSES (exit 2) if it cannot ==="
LDW="$T/wire-ledgers"; mkdir -p "$LDW"
# An owner pid that cannot be alive. H9b hardcodes 999999; this walks down from it, because a box whose
# pid_max reaches that value would make the ledger read as a LIVE run — the sweep would then abstain BY
# DESIGN and the arm would measure nothing while staying green.
WIRE_OWNER=999999; while kill -0 "$WIRE_OWNER" 2>/dev/null; do WIRE_OWNER=$((WIRE_OWNER - 1)); done
PW="$(plant "$T/wire-fixture" | tail -1)"
printf '%s|bash %s\n' "$PW" "$T/wire-fixture/scripts/orchestrator-harness/orch-loop.sh" > "$LDW/run-$WIRE_OWNER-wire.pids"
sleep 0.3
ck "the wiring fixture is ALIVE and recorded only in a KILLED run's ledger (pid $PW, owner $WIRE_OWNER) — otherwise this arm measures nothing" \
   "$(alive "$PW" && [ -f "$LDW/run-$WIRE_OWNER-wire.pids" ] && echo 0 || echo 1)"
OUT="$(wire_init "$LDW" "$T/wire-child1" 2>&1)"; rc=$?
ck "fixture_hermetic_init RETURNS when the stale fixture is reapable (rc=$rc, want 0)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "…and it returned to the CALLER, so everything BEFORE the marker is init's own output and everything after it belongs to the teardown" \
   "$([ -n "$(wire_phase "$OUT")" ] && echo 0 || echo 1)"
# ⛔ THE SWEEP MUST HAVE HAPPENED DURING init, which is the contract that makes the refusal message
# ("refusing to add more FIXTURES") true: a run that sweeps only at teardown has already planted.
case "$(wire_init_output "$OUT")" in
  *"swept 1 fixture"*) ok "…and the SWEEP RAN DURING init — before this run plants anything — not at its teardown" ;;
  *) bad "the sweep did not run during init (mutant M1: the call site was neutralised; or M3: it was moved to the teardown): $OUT" ;;
esac
sleep 0.2
ck "…and the killed run's fixture is GONE from the process table (pid $PW), so the next run really does recover what a kill left" \
   "$(alive "$PW" && echo 1 || echo 0)"
[ -f "$LDW/run-$WIRE_OWNER-wire.pids" ] && bad "the swept ledger was left behind — every later run re-walks it" \
  || ok "…and its ledger is removed, so no later run re-walks it"

# ── H9c-2: the REFUSAL at the call site — unreadable/unreapable state fails CLOSED (#3268) ──────
# ⛔ A SWEEP THAT FAILS SILENTLY IS THE #3416 DEFECT ITSELF: the old code degraded to "nothing to do"
# and the box accumulated 145 controllers. The call site's second effect is that a survivor turns into
# `exit 2` with a message, so the suite REFUSES to add fixtures to a box that is already leaking.
# A mutation that keeps the sweep but drops the refusal must red HERE and nowhere else.
LDR="$T/wire-refuse"; mkdir -p "$LDR"
WIRE_Z="$(forge_unreapable)"
WIRE_ZPID="${WIRE_Z%% *}"; WIRE_ZHOLD="${WIRE_Z##* }"
if [ -z "$WIRE_ZPID" ]; then
  bad "could not forge an unreapable fixture (no perl and no python3 to fork a zombie) — the refusal arm measured NOTHING"
else
  ck "the forged survivor is a ZOMBIE that SIGKILL cannot remove (pid $WIRE_ZPID), so the sweep cannot succeed" \
     "$(kill -0 "$WIRE_ZPID" 2>/dev/null && echo 0 || echo 1)"
  ck "…and it is NOT a process-group id, so the reaper signals that pid alone (no unrelated group is hit)" \
     "$(kill -0 -- "-$WIRE_ZPID" 2>/dev/null && echo 1 || echo 0)"
  printf '%s\n' "$WIRE_ZPID" > "$LDR/run-$WIRE_OWNER-refuse.pids"
  OUT="$(wire_init "$LDR" "$T/wire-child2" 2>&1)"; rc=$?
  ck "fixture_hermetic_init REFUSES (rc=$rc, want 2) when a previous run's fixture survived the sweep" \
     "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
  case "$(wire_init_output "$OUT")" in *"SURVIVED the sweep"*) ok "…and the sweep's own report names the survivor, so the refusal is a MEASUREMENT" ;;
                  *) bad "the survivor was not reported, so the refusal is not evidence: $OUT" ;; esac
  case "$(wire_init_output "$OUT")" in *"refusing to add more fixtures"*) ok "…and init says it will not add fixtures to a box that is already leaking (fail CLOSED)" ;;
                  *) bad "init did not refuse in words: $OUT" ;; esac
  # ⛔ AND THE REFUSAL MUST FIRE BEFORE init RETURNS — otherwise the run already planted its own
  # fixtures on top of the leak, and the message above is a lie (review cycle 2, P1). Scope, stated
  # exactly as measured: under M3 the `rc=2` row still PASSES (a teardown `exit 2` is still an
  # `exit 2`), and the two message rows above red only because `wire_init_output` slices them to
  # init's own output — this row is the one that NAMES the phase and says why it is wrong.
  case "$OUT" in
    *INIT-RETURNED*) bad "the refusal did NOT fire before init returned — either it fired at TEARDOWN (the run had already planted on top of the leak) or not at all: $OUT" ;;
    *) ok "…and it refused BEFORE returning control to the caller, so nothing was planted on top of the leak" ;;
  esac
fi
# ⛔ BOUNDED, AND WITHOUT `wait`: the holder is a background child of the `$( … )` SUBSTITUTION, not
# of this shell, so `wait` cannot reap it (it answers 127 and waits for nothing). Its leftover argv
# also carries `$T/`, so a slow exit would make H10/H12 report a survivor that is not a fixture — the
# wrong diagnosis at the end of the suite. Poll, then escalate.
if [ -n "$WIRE_ZHOLD" ]; then
  kill "$WIRE_ZHOLD" 2>/dev/null
  WIRE_I=0
  while kill -0 "$WIRE_ZHOLD" 2>/dev/null && [ "$WIRE_I" -lt 40 ]; do sleep 0.05; WIRE_I=$((WIRE_I + 1)); done
  kill -9 "$WIRE_ZHOLD" 2>/dev/null
fi
rm -rf "$LDR" "$LDW" 2>/dev/null
rm -f "$T"/forge-unreapable.$$.* 2>/dev/null

echo "=== H10: this suite asserts its OWN hermeticity — the read is not vacuous, and it ends empty ==="
# ⛔ THE ASSERTION THE SUITE COULD NOT MAKE ABOUT ITSELF. `fixture_reap_all` can only speak about ids
# the LEDGER holds; a fixture that slipped the ledger would leave a green teardown over a live
# process. `fixture_run_survivors` reads the PROCESS TABLE for this run's own temp dir instead, so it
# catches what the bookkeeping missed — and it is the read `fixture_teardown` now fails on.
P10="$(plant "$T/h10" | tail -1)"
sleep 0.3
OUT="$(fixture_run_survivors "$T" 2>&1)"
case "$OUT" in
  *"$P10"*) ok "the hermeticity read FINDS a live fixture executing from this run's dir (pid $P10), so it is not vacuous" ;;
  *) bad "the hermeticity read missed a live fixture (pid $P10): $OUT" ;;
esac
fixture_reap_all >/dev/null 2>&1
sleep 0.2
OUT="$(fixture_run_survivors "$T" 2>&1)"
ck "…and after the reap NOTHING executes from it (a survivor here is the false PASS #3416 is)" "$([ -z "$OUT" ] && echo 0 || echo 1)"
[ -z "$OUT" ] || printf '%s\n' "$OUT" | sed 's/^/       /'

echo "=== H11: the trap set covers EXIT, INT, TERM and HUP — the teardown is reachable on all of them ==="
# ⛔ WHY A TRAP-SET ARM AND NOT A SIGNAL ARM: driving a real SIGKILL proves the trap does NOT run
# (that is the whole point of H9b's recovery), and driving INT/TERM/HUP here would restart this whole
# suite. The trap set is the contract that makes the teardown reachable, so it is pinned directly —
# and it is the arm that reddens if a future edit drops HUP.
for _s in EXIT INT TERM HUP; do
  case "$(trap -p "$_s" 2>/dev/null)" in
    "") bad "no $_s trap is installed — a run killed by $_s would leave its fixtures behind" ;;
    *)  ok "…a $_s trap is installed ($(trap -p "$_s" 2>/dev/null))" ;;
  esac
done

echo "=== H12: the run's final state — no fixture executes from this run's temp dir ==="
LEFT="$(fixture_run_survivors "$T" 2>/dev/null)"
ck "no process survives this run (temp dir $T)" "$([ -z "$LEFT" ] && echo 0 || echo 1)"
[ -z "$LEFT" ] || printf '%s\n' "$LEFT" | sed 's/^/       /'

echo "───────────────────────────────────────────────"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
