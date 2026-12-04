#!/usr/bin/env bash
# fixture-hermetic.sh — a suite's fixtures must not outlive the suite (agent-infra#3011).
#
# THE DEFECT THIS CLOSES. `harness-refresh.test.sh` starts REAL controllers
# (`bash <tree>/scripts/orchestrator-harness/orch-loop.sh`) to exercise the identity arm, and its
# teardown was `trap 'rm -rf "$T"' EXIT` — which removes the temp dir and reaps NOTHING. A deleted
# cwd does not end a process, and the fixture controller's own script is `read -r _ < <fifo>`, so
# each one parks forever at 0 CPU and is reparented to 1 when the suite exits.
# MEASURED 2026-10-28 on `pi-cell-4`: 145 such controllers, load 33–39 on 8 cores, most executing
# from `/tmp/harness-refresh.<rand>/…` dirs that no longer exist. That is category A: the box's
# entire headroom silently destroyed, read by the fleet as "the cell is busy", and a FALSE PASS for
# the suite that leaked it (exit 0 while leaving live processes behind).
#
# THE GOAL. A leaked controller is visible and the suite that leaked it fails (#3011's acceptance),
# not merely "impossible if the code is right": the reaper VERIFIES, and reports survivors.
#
# ⛔ WHY THE GROUP, AND WHEN `$!` IS (AND IS NOT) THE RIGHT ID.
# `harness-refresh.test.sh` starts its controller inside `$( ... )`, so the background job is a
# GRANDCHILD: killing the WRAPPER's id orphans the controller (the very shape #3011 is about, and
# `reap()` in that suite already documents a measured 9-survivor variant of it). So each fixture
# process is started in its OWN process group, and the group is what gets signalled.
# `$!` is used deliberately, and it is CORRECT on the tested paths: the pgid is established BEFORE
# `exec` (perl `setpgrp`, or `setsid`), so the process keeps its own pid and leads its own group —
# `$!` therefore IS the group leader's id. (That is the POSIX reason `setsid()` must be called by a
# NON-leader: a background child is not a leader, so the call succeeds and the new group id equals
# its pid.) What is NOT safe is assuming it always holds: on the fallback path below no group is
# created, so the recorded id is a plain pid. The teardown therefore RESOLVES the kind at signal time
# (`fixture_terminate` / `fixture_alive_id`) rather than assuming a group — see the residual note,
# which now describes what the code actually does.
# The portable idiom is the one `refresh-candidates.sh` already uses (`setpgrp`), NOT `setsid`,
# which macOS does not ship (verified: `command -v setsid` is empty on darwin, present on the cells).
#
# STATED RESIDUALS.
#   * Neither `perl` nor `setsid` on PATH: the fixture still runs, but in the CALLER's group, so the
#     reaper signals the PID alone (there is no group of ours to signal) and names that limit on
#     stderr. Descendants the fixture forked may survive; the fixture process itself is still
#     SIGNALLED AND VERIFIED dead. Both platforms we ship to have perl (verified darwin + the cell
#     image), so the tested path is always the group.
#   * A pgid recycled by the OS between the start and the teardown would be a different process. The
#     window is the suite's own runtime and the ledger is truncated before use; the exposed pid set
#     is the group we created, and the teardown re-reads its OWN ledger.

FIXTURE_PGID_FILE=""
FIXTURE_REAP_GRACE="${FIXTURE_REAP_GRACE:-5}"
FIXTURE_TMP_TO_REMOVE=""
# ── the durable run ledger (agent-infra#3416) ───────────────────────────────────────────────────
# ⛔ THE LEDGER MUST OUTLIVE THE SUITE, OR THE REAPER CANNOT BE REACHED. Before #3416 the ledger was
# `<suite temp dir>/.pgids` — INSIDE the directory `fixture_teardown` `rm -rf`s. That is harmless on
# the one path where the teardown runs, and useless on every path where it does not:
#   • SIGKILL is UNCATCHABLE, and the shard driver's own bound is exactly `kill -TERM -<pgid>`, then
#     ONE SECOND later `kill -KILL -<pgid>` (`scripts/run-bash-shards.sh`, shard_shard_escalate).
#   • Every fixture is deliberately put in its OWN process group (fixture_start_group), so the
#     driver's group signal does not reach it either — only the suite's trap can.
#   • So a killed suite's fixtures are never signalled, and their pids were recorded in a file that
#     the NEXT run never reads: it builds a fresh `$T/.pgids` and truncates that.
# MEASURED on this box before the fix: one SIGKILLed run left
#   `bash <tmp>/fixture-hermetic.C4xS3X/root2/scripts/orchestrator-harness/orch-loop.sh` at `ppid 1`,
# and it was still there — reaped by nothing — across the next three runs, i.e. exactly the #3011
# accumulation (145 controllers, load 39) that the guard refuses over, one level up.
# The ledger now lives OUTSIDE the suite's temp dir, one file per run, and `fixture_hermetic_init`
# SWEEPS the files whose owner is gone BEFORE it plants anything of its own (fixture_sweep_stale).
FIXTURE_LEDGER_DIR="${FIXTURE_LEDGER_DIR:-${TMPDIR:-/tmp}/fixture-hermetic-ledgers}"
FIXTURE_RUN_LEDGER=""

# ── placement guard ──────────────────────────────────────────────────────────────────────────────
# ⛔ THE POLARITY IS "A CONTROLLER IS EXECUTING FROM A LIVE CELL ROOT", NOT "A CELL DIRECTORY EXISTS".
# A directory is a STALE FLAG: /tmp/cell-home exists on a laptop that once ran a cell fixture (verified
# on this box, with no controller behind it), so dir-presence would refuse every local run — a false
# block on a healthy machine, which is the failure class this repo calls a stale flag that records a
# past state and is never revalidated. A controller executing from the root is a MEASUREMENT of the
# condition that actually matters: this box is running the fleet, so a suite here leaks onto capacity.
fixture_live_controllers() { # -> "<pid> <root>" per line
  # ⛔ THE DEFAULT SET MUST INCLUDE THE ENV'S OWN ANSWER. The orchestrator directory is configurable
  # (`deploy-mac-orchestrator.sh` sets `O="${O:-$HOME/orchestrator}"`), and this repo's own README
  # documents a real cell logging from `/home/cmux/orchestrator/…` — a path matching NEITHER
  # original root, so a genuinely live box was silently skipped and the guard abstained (review,
  # cycle 2). The roots above are real; the set was simply not closed over the two variables that
  # decide where the fleet actually lives.
  # `${FIXTURE_LIVE_ROOTS-…}` uses NO COLON on purpose: an explicitly EMPTY value then means "no
  # roots", which is the seam a minimal fixture uses. With `${…:-…}` an empty value silently fell
  # back to the host defaults, so that seam could never do what it said.
  local roots="${FIXTURE_LIVE_ROOTS-/tmp/cell-home /home/cmux/harness ${CELL_HOME:-} ${O:-$HOME/orchestrator}}"
  local r live_roots="" seen=" "
  for r in $roots; do
    [ -n "$r" ] || continue
    [ -d "$r" ] || continue
    case "$seen" in *" $r "*) continue ;; esac   # a root listed twice must not count two controllers
    seen="$seen$r "
    live_roots="$live_roots $r"
  done
  [ -n "$live_roots" ] || return 0
  # ONE `ps` for every root, and each process reported ONCE: scanning per root double-counted any
  # controller whose path matched two roots (e.g. `$HOME` and `$HOME/orchestrator`), inflating the
  # count in the refusal. `-ww` because `ps` otherwise truncates the command at the terminal width —
  # and the root path is exactly the part that gets cut, so the guard would abstain about a live cell.
  # ⛔ THE ROOTS GO IN THE ENVIRONMENT, NOT IN `awk -v` (agent-infra#3416). `ps | awk -v roots=…`
  # forked into ONE pipeline, so `ps` can list the awk process itself — and its own argv then carries
  # every live root, which the loop below reads as a controller. Measured: a probe built this way
  # reported its own `awk -v roots /var/…/fixture-hermetic.qrIYuQ/root1` as pid 71111 of the cell. A
  # false match here REFUSES an honest run (a false block on a healthy box), and under load — when the
  # scan is slow and overlap is likely — it is not rare. `ENVIRON` never appears in an argv.
  # ⛔ AND THE ASSIGNMENT IS REPEATED ON THE `awk` STAGE, because `F_ROOTS=… ps | awk` exports it to
  # `ps` ONLY. The first cut of this fix did exactly that, so awk saw an EMPTY root list, the guard
  # found no controller, and H8's driver ran the WHOLE derived shard list (the recursive
  # full-population run that file's own H8 comment warns about) — the suite then never finished.
  F_ROOTS="$live_roots" ps -A -o pid=,args= -ww 2>/dev/null | F_ROOTS="$live_roots" awk '
    BEGIN { n = split(ENVIRON["F_ROOTS"], R, " ") }
    /orch-loop\.sh/ {
      for (i = 1; i <= n; i++) if (R[i] != "" && index($0, R[i] "/")) { print $1, R[i]; next }
    }'
}

# ── ephemeral-CI predicate ──────────────────────────────────────────────────────────────────────
# ⛔ A CI RUNNER IS NOT A LIVE CELL — AND THIS GUARD COULD NOT TELL (agent-infra#3411). Every GitHub
# Actions job sets `CI=true`. On the self-hosted runner the job's HOME is `/home/cmux` and its install
# root sits under `/opt/gh-runner-ai-cell1-*`, so the RUNNER ITSELF legitimately lives under a root
# `fixture_live_controllers` reads as an operator's cell: `script-validate` refused with EX_CONFIG
# (78) on `main` and so on every shell-touching PR, naming a controller the job itself had started.
# The refusal also contradicted its own remedy — it tells the operator to "Run it on a laptop or CI
# instead", and then refused there.
# ⛔ WHY THE ENV MARKER IS THE RIGHT DISCRIMINATOR, AND WHY IT IS NOT A NEW BYPASS. The hazard is a
# PERSISTED operator cell: a fixture controller left there is indistinguishable from a real one
# (#3011: 145 leaked controllers, load 39 on 8 cores) and the fleet reads the load as its own busy
# signal. An ephemeral runner is discarded with the job, so there is no persisted cell to poison.
# `CI` names exactly that difference and is read here as WHERE THIS PROCESS RUNS, never as a switch
# that turns the guard off: the refusal arms in the contract suite drive `CI` unset, so a developer
# running the suite on their own cell still gets 78 — and the deliberate opt-out that already exists
# (`HARNESS_SUITE_ALLOW_LIVE_CELL=1`) remains the strictly stronger, explicitly-typed escape.
# Deliberately NOT `GITHUB_ACTIONS`-only: the marker belongs to CI in general, and a provider list
# would quietly re-arm the refusal on the next runner we adopt.
fixture_is_ephemeral_ci() {
  case "$(printf '%s' "${CI:-}" | tr '[:upper:]' '[:lower:]')" in
    1 | true | yes) return 0 ;;
  esac
  return 1
}

fixture_guard_placement() { # [suite-name]
  local suite="${1:-this suite}" live n
  live="$(fixture_live_controllers)"
  [ -n "$live" ] || return 0
  n=$(printf '%s\n' "$live" | wc -l | tr -d ' ')
  if [ "${HARNESS_SUITE_ALLOW_LIVE_CELL:-0}" = "1" ]; then
    printf '  ⚠️  %s: running on a LIVE cell (%s controller(s)) — allowed by HARNESS_SUITE_ALLOW_LIVE_CELL=1\n' \
      "$suite" "$n" >&2
    return 0
  fi
  # ⛔ CHECKED BEFORE THE REFUSAL, AND IT IS A WARNING, NEVER SILENT: the exemption is about where
  # the process runs, so it must still say that a cell-shaped root matched — an operator reading CI
  # logs should be able to see the guard considered the hazard and why it allowed the run.
  if fixture_is_ephemeral_ci; then
    printf '  ⚠️  %s: %s controller(s) match a live cell root, but this is CI (an ephemeral runner), not an operator cell — allowed, not refused (agent-infra#3411)\n' \
      "$suite" "$n" >&2
    printf '%s\n' "$live" | sed 's/^/     (CI) pid /' >&2
    return 0
  fi
  {
    printf '\n❌ %s REFUSES TO RUN ON A LIVE CELL\n\n' "$suite"
    printf '   %s controller(s) are executing from a live cell root:\n' "$n"
    printf '%s\n' "$live" | sed 's/^/     pid /'
    printf '\n   A cell is a CAPACITY RESOURCE: the fleet reads its load as its own busy signal, and a\n'
    printf '   fixture controller left behind here is indistinguishable from a real one (#3011: 145\n'
    printf '   leaked controllers, load 39 on 8 cores). The fixture REAPER (fixture-hermetic.sh) now\n'
    printf '   removes what a suite starts, but a suite still has no business running on a live cell.\n\n'
    printf '   Run it on a laptop or CI instead. To override deliberately:\n'
    printf '     HARNESS_SUITE_ALLOW_LIVE_CELL=1 bash %s\n' "$suite"
  } >&2
  exit 78   # EX_CONFIG — a refusal, not a test failure
}

# ── grouped start ────────────────────────────────────────────────────────────────────────────────
fixture_start_group() { # <cmd...> -> prints the pid (== pgid) of the started process
  local pid
  # ⛔ THE CHILD'S STREAMS MUST BE SEVERED HERE, and the reason is measured: callers capture the pid
  # as `pid="$(fixture_start_group …)"` (a PIPE), and `$( … )` reads until EVERY writer closes it.
  # A live controller holds its inherited stdout for its whole lifetime, so the substitution would
  # BLOCK until the controller exited — the fixture would hang instead of returning an id. Same
  # defect class `refresh-candidates.sh` records as "the capture must not be a pipe".
  if command -v perl >/dev/null 2>&1; then
    # `setpgrp(0,0)` then `exec`: the process keeps perl's pid and already leads its own group, so
    # `$!` IS the pgid — no fork, no window in which we hold the wrong id.
    perl -e 'setpgrp(0,0); exec @ARGV' -- "$@" >/dev/null 2>&1 </dev/null &
  elif command -v setsid >/dev/null 2>&1; then
    setsid "$@" >/dev/null 2>&1 </dev/null &   # Linux: `setsid` execs in place for a non-leader, so `$!` is the leader
  else
    printf '  ⚠️  fixture-hermetic: neither perl nor setsid on PATH — starting in the CALLER group; the reaper can only signal this pid (descendants it forks may survive)\n' >&2
    "$@" >/dev/null 2>&1 </dev/null &
  fi
  pid=$!
  # ⛔ THE ARGV IS RECORDED WITH THE PID (agent-infra#3416). A pid alone cannot be acted on safely a
  # run later: the number may have been RECYCLED, and signalling it then kills something that has
  # nothing to do with us. The recorded argv is the proof `fixture_reap_one` re-checks before it
  # signals, so a stale ledger can only ever reach a process that is demonstrably this fixture.
  [ -n "$FIXTURE_PGID_FILE" ] && printf '%s|%s\n' "$pid" "$*" >> "$FIXTURE_PGID_FILE" 2>/dev/null
  printf '%s\n' "$pid"
}

# ── teardown ────────────────────────────────────────────────────────────────────────────────────
# ⬛ THE READ IS SEPARATE FROM THE ACT, on purpose. "Which groups survive" is EVIDENCE, and a reaper
# that signals and returns is indistinguishable from one that signalled the wrong id — the question in
# #3011 is whether the fixture is GONE, never whether the teardown ran. Separating them also makes the
# detector testable on its own: the contract suite drives `fixture_survivors` with a group left alive
# on purpose, so a green H4 cannot be a vacuous one (H5).
# ── group-or-pid resolution ────────────────────────────────────────────────────────────────────
# ⛔ THE RECORDED ID IS NOT ALWAYS A GROUP. On the perl/setsid paths it is (the pgid is set before
# `exec`), so signal the GROUP: that ends the controller AND anything it forked. On the fallback
# path no group was created, so the id is a plain pid and `kill -TERM -- -<id>` hits NOTHING — which
# made a group-only reaper report "all gone" over a LIVE fixture: the exact false PASS #3011 is
# about, sitting on the one path its own stderr warning claimed to handle. So resolve at signal time,
# probing the GROUP first: a group whose leader has already exited still exists while its children
# live, and that is precisely the case an "is this pid a leader?" (`ps -o pgid=`) test gets WRONG.
fixture_terminate() { # <sig> <id> — the group when one exists, else the process
  # ⛔ `0` IS REJECTED AS WELL AS NON-NUMERIC. `kill -0 -- -0` SUCCEEDS ("-0" is the CALLER's own
  # process group), so `fixture_terminate TERM 0` would TERM the suite itself and its siblings, and
  # `fixture_alive_id 0` would report a permanent false leak. `$!` is never 0, so this is latent
  # rather than reachable today — but these are plain functions in a sourced helper with nothing
  # restricting the ids to the ledger, and "numeric" must not silently include 0.
  case "${2:-}" in ''|*[!0-9]*|0) return 0 ;; esac
  if kill -0 -- "-$2" 2>/dev/null; then kill -"$1" -- "-$2" 2>/dev/null
  else kill -"$1" "$2" 2>/dev/null; fi
}

fixture_alive_id() { # <id> -> 0 when the recorded group OR process is still alive
  case "${1:-}" in ''|*[!0-9]*|0) return 1 ;; esac
  kill -0 -- "-$1" 2>/dev/null || kill -0 "$1" 2>/dev/null
}

# ── durable run ledger ────────────────────────────────────────────────────────────────────────
fixture_ledger_path() { # -> a fresh, DURABLE, per-run ledger path (never inside the suite's temp dir)
  mkdir -p "$FIXTURE_LEDGER_DIR" 2>/dev/null || return 1
  chmod 700 "$FIXTURE_LEDGER_DIR" 2>/dev/null
  printf '%s\n' "$FIXTURE_LEDGER_DIR/run-$$-${RANDOM}${RANDOM}.pids"
}

fixture_ledger_owner() { # <ledger-path> -> the pid of the run that created it (empty when absent)
  # ⛔ THE OWNER LIVES IN THE FILE'S NAME, NOT IN A HEADER LINE. A header is the natural place, and it
  # does not survive: `fixture_reap_all` TRUNCATES the ledger before it signals (so a re-entrant trap
  # cannot re-signal a recycled id), which erases any header the moment the first reap runs. The name
  # is written once by the kernel-level fact of the fork and is never rewritten. Caught by H9, which
  # is why that arm asserts the owner is recoverable instead of assuming it.
  local b
  b="$(basename "${1:-}" 2>/dev/null)" || return 0
  case "$b" in run-*) ;; *) return 0 ;; esac
  b="${b#run-}"
  b="${b%%-*}"
  case "$b" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s\n' "$b"
}

fixture_argv_of() { # <pid> -> that process's argv (empty when the pid is gone)
  # ⛔ THE PID GOES IN THE ENVIRONMENT, NOT IN `awk -v` — the same self-match hazard the placement
  # guard carries a note about. `ps | awk -v p=…` can list the awk process itself.
  # ⛔ REPEATED ON THE `awk` STAGE: a variable prefixed to `ps` is exported to `ps` ONLY. Missing this
  # made `ENVIRON["F_WATCH_PID"]` empty, so this returned nothing for a LIVE pid, `fixture_reap_one`
  # read that as "already gone", and the teardown reported success over four live fixtures — a false
  # PASS in the reaper itself. (Caught by H12, which is exactly why that arm reads the process table.)
  F_WATCH_PID="$1" ps -A -o pid=,args= -ww 2>/dev/null | F_WATCH_PID="$1" awk '
    ENVIRON["F_WATCH_PID"] != "" && $1 == ENVIRON["F_WATCH_PID"] {
      sub(/^[[:space:]]*[0-9]+[[:space:]]*/, ""); print; exit
    }'
}

fixture_owner_alive() { # <pid> -> 0 when that pid is still the LIVE run that wrote a ledger
  local args
  case "${1:-}" in ''|*[!0-9]*|0) return 1 ;; esac
  kill -0 "$1" 2>/dev/null || return 1
  # ⛔ ALIVE IS NOT ENOUGH: a pid from an old ledger may have been recycled by anything at all. The
  # owner must still LOOK like a fixture run, or a stale ledger would pin a live sweep for ever and
  # (worse) a concurrent-run check would be satisfied by an unrelated process.
  args="$(fixture_argv_of "$1")"
  case "$args" in
    *fixture-hermetic* | *harness-refresh*) return 0 ;;
  esac
  return 1
}

fixture_run_survivors() { # [dir] -> "<pid> <ppid> <argv>" for every process executing from <dir>/
  # ⛔ THE ASSERTION THIS SUITE COULD NOT MAKE ABOUT ITSELF (#3416). The reaper can only speak about
  # ids it RECORDED; a fixture that slipped the ledger would make a green teardown a FALSE PASS, the
  # class #3011/#3416 both belong to. This reads the PROCESS TABLE for the run's own temp dir instead
  # of the ledger, so it catches what the ledger missed. `ENVIRON` again: the read must not match the
  # awk that performs it.
  local d="${1:-$FIXTURE_TMP_TO_REMOVE}"
  [ -n "$d" ] || return 0
  case "$d" in */) ;; *) d="$d/" ;; esac
  F_RUN_DIR="$d" ps -A -o pid=,ppid=,args= -ww 2>/dev/null | F_RUN_DIR="$d" awk '
    ENVIRON["F_RUN_DIR"] != "" && index($0, ENVIRON["F_RUN_DIR"]) { print }'
}

fixture_reap_one() { # <id> [expected-argv-marker] -> 0 gone (or never ours); 1 could not be reaped
  # ⛔ VERIFY BY PID **AND** ARGV BEFORE SIGNALLING. A reaper that signals a number it merely
  # recognises is the "killed the wrong thing" failure the fleet's reaping rules forbid: on the group
  # path the id is a pgid, and a recycled one is somebody else's process group. A mismatch is
  # REPORTED and left alone — a false negative costs one stale fixture and is visible; a false
  # positive costs a lane.
  local id="$1" want="${2:-}" i
  fixture_verify_id "$id" "$want" || return 0
  fixture_terminate TERM "$id"
  i=0
  while [ "$i" -lt $(( FIXTURE_REAP_GRACE * 5 )) ]; do
    fixture_alive_id "$id" || return 0
    sleep 0.2; i=$((i + 1))
  done
  fixture_terminate KILL "$id"
  sleep 0.2
  fixture_alive_id "$id" && return 1
  return 0
}

fixture_sweep_stale() { # -> 0 when no previous run's fixture is left; nonzero = survivors
  # ⛔ THIS IS THE RECOVERY THE `trap` CANNOT PROVIDE (#3416). A run killed by SIGKILL — the shard
  # bound's own escalation, a platform kill, `kill -9` — never reaches ANY trap, so its fixtures are
  # orphaned to `ppid 1` with their only record in this directory. The next run reaps them here, by
  # the exact pid the dead run recorded, and only after proving that pid is still that fixture.
  # ⛔ AND IT MUST NOT TOUCH A CONCURRENT RUN: a ledger whose owner is ALIVE is that run's property —
  # it will reap its own file. That is the control which keeps this from killing another lane's live
  # fixtures on a busy box, and it is why the sweep keys on the owner pid rather than on a name
  # pattern (`pkill -f` is how a live lane gets killed; it is never the answer).
  local f owner line id want survivors=0 total=0 gone=0
  [ -d "$FIXTURE_LEDGER_DIR" ] || return 0
  for f in "$FIXTURE_LEDGER_DIR"/run-*.pids; do
    [ -f "$f" ] || continue
    [ "$f" = "$FIXTURE_RUN_LEDGER" ] && continue
    owner="$(fixture_ledger_owner "$f")"
    if fixture_owner_alive "$owner"; then continue; fi
    total=0; gone=0
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue ;; esac
      id="${line%%|*}"
      want="${line#*|}"
      [ "$want" = "$line" ] && want=""     # a legacy pid-only line: no argv to verify against
      total=$((total + 1))
      if fixture_reap_one "$id" "$want"; then gone=$((gone + 1)); else survivors=$((survivors + 1)); fi
    done < "$f"
    if [ "$survivors" -eq 0 ]; then
      rm -f "$f"
      [ "$total" -eq 0 ] || printf '  ♻️  fixture-hermetic: swept %s fixture(s) left by a previous (killed) run — ledger %s\n' \
        "$gone" "$(basename "$f")" >&2
    else
      printf '  ❌ fixture-hermetic: %s fixture(s) from a previous run SURVIVED the sweep (ledger %s)\n' \
        "$survivors" "$f" >&2
    fi
  done
  return "$survivors"
}

fixture_survivors() { # <id...> -> prints each survivor; returns the count (READ ONLY)
  local id survivors=0 what
  for id in "$@"; do
    case "$id" in ''|*[!0-9]*|0) continue ;; esac
    fixture_alive_id "$id" || continue
    survivors=$((survivors + 1))
    if kill -0 -- "-$id" 2>/dev/null; then what="process group $id"; else what="pid $id"; fi
    printf '  ❌ FIXTURE LEAK: %s survived the teardown\n' "$what" >&2
    # ⛔ NOT `ps -g`: on macOS `-g` selects by SECURITY GROUP, not process group, so it would print
    # the login user's whole process table as if it were the leak — the report would name everything
    # on the box and nothing about the fixture. Filter the process-group COLUMN (and, on the fallback
    # path where the group is the CALLER's, the pid column) instead — that is portable.
    ps -A -o pid=,ppid=,pgid=,args= -ww 2>/dev/null | awk -v id="$id" '$3 == id || $1 == id' | sed 's/^/       /' >&2
  done
  return "$survivors"
}

fixture_verify_id() { # <id> [argv-marker] -> 0 when the id is alive AND is still this fixture
  # The ownership check that both reapers share. Split out so "is this ours?" is answered in ONE
  # place: a bug here is a signal aimed at a process that has nothing to do with us.
  local id="$1" want="${2:-}" args
  case "$id" in ''|*[!0-9]*|0) return 1 ;; esac
  fixture_alive_id "$id" || return 1
  [ -n "$want" ] || return 0
  args="$(fixture_argv_of "$id")"
  [ -n "$args" ] || return 1
  case "$args" in
    *"$want"*) return 0 ;;
  esac
  printf '  ⚠️  fixture-hermetic: recorded id %s no longer carries the recorded argv of this fixture — NOT signalling (recycled id)\n' \
    "$id" >&2
  return 1
}

fixture_reap_all() { # -> 0 when every recorded group is gone; nonzero = number of survivors
  local content line id want survivors=0 survived_ids="" ids="" i alive
  [ -n "$FIXTURE_PGID_FILE" ] && [ -f "$FIXTURE_PGID_FILE" ] || return 0
  # ⛔ READ, THEN TRUNCATE, THEN ACT — and read onto the STACK (`<<<`), not from the file, so the
  # re-entrant case is safe: a trap that fires while this is running must not re-signal a recycled id,
  # and the work list must not disappear underneath the loop.
  content="$(grep -v '^#' "$FIXTURE_PGID_FILE" 2>/dev/null)"
  : > "$FIXTURE_PGID_FILE"
  [ -n "$content" ] || return 0
  # ⛔ TWO PHASES, NOT ONE LOOP OF `fixture_reap_one` (measured against the shard bound). The driver's
  # bound gives the suite ONE SECOND between `kill -TERM -<pgid>` and `kill -KILL -<pgid>`, so the
  # TERM MUST REACH EVERY FIXTURE BEFORE ANY OF THEM IS WAITED ON. A per-fixture "TERM, then wait up to
  # FIXTURE_REAP_GRACE" loop spends the whole window on the first stubborn fixture and lets the group
  # KILL land on fixtures that were never signalled at all — the leak this file exists to close.
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id="${line%%|*}"
    want="${line#*|}"
    [ "$want" = "$line" ] && want=""
    fixture_verify_id "$id" "$want" || continue
    case " $ids " in *" $id "*) continue ;; esac   # a duplicate line must not be signalled twice
    ids="$ids $id"
    fixture_terminate TERM "$id"
  done <<< "$content"
  [ -n "$ids" ] || return 0
  i=0
  while [ "$i" -lt $(( FIXTURE_REAP_GRACE * 5 )) ]; do
    alive=""
    for id in $ids; do fixture_alive_id "$id" && alive="$alive $id"; done
    [ -z "$alive" ] && break
    sleep 0.2; i=$((i + 1))
  done
  for id in $ids; do
    fixture_alive_id "$id" || continue
    fixture_terminate KILL "$id"
  done
  sleep 0.2
  for id in $ids; do
    fixture_alive_id "$id" || continue
    survivors=$((survivors + 1))
    survived_ids="$survived_ids $id"
  done
  [ "$survivors" -eq 0 ] && return 0
  # shellcheck disable=SC2086
  fixture_survivors $survived_ids >/dev/null || :     # the evidence goes to stderr
  return "$survivors"
}

fixture_hermetic_init() { # [temp-dir-to-remove]
  # ⛔ ONE ARGUMENT, AND IT IS THE TEMP DIR — THE LEDGER IS NOT THE CALLER'S TO PLACE (#3416). The
  # old signature took the ledger path first, and both callers passed a path INSIDE the temp dir they
  # then deleted, which is the defect: the record of what to kill was deleted by the teardown that
  # failed to kill it. A legacy two-argument call still degrades safely (the first argument is only
  # `rm -rf`d, and the ledger is derived durably), so an unmigrated caller leaks nothing.
  FIXTURE_TMP_TO_REMOVE="${1:-}"
  FIXTURE_RUN_LEDGER="$(fixture_ledger_path)" || FIXTURE_RUN_LEDGER=""
  # ⛔ A LEDGER THAT CANNOT BE WRITTEN TURNS THE REAPER INTO A NO-OP WITH NO MESSAGE: every record
  # would be silently skipped and `fixture_reap_all` would answer "nothing to do" forever — the same
  # "an enforcer that cannot fire" class the header calls category A. Refuse instead of degrading.
  if [ -z "$FIXTURE_RUN_LEDGER" ]; then
    printf '  ❌ fixture-hermetic: cannot create a durable run ledger under %s — refusing to run fixtures that cannot be reaped\n' \
      "$FIXTURE_LEDGER_DIR" >&2
    exit 2
  fi
  FIXTURE_PGID_FILE="$FIXTURE_RUN_LEDGER"
  : > "$FIXTURE_PGID_FILE" 2>/dev/null || {
    printf '  ❌ fixture-hermetic: cannot write the pgid ledger at %s — refusing to run fixtures that cannot be reaped\n' "$FIXTURE_PGID_FILE" >&2
    exit 2
  }
  # ⛔ THE PREVIOUS RUNS ARE REAPED *HERE*, BEFORE THIS RUN PLANTS ANYTHING (#3416). A suite that
  # only cleans up after itself cannot clean up after the run that was killed — the whole point of the
  # durable ledger is that the NEXT run is the one that can. Refusing (exit 2, a REFUSAL rather than a
  # test failure) when a stale fixture cannot be reaped is the explicit, paged check the issue asks
  # for: a silent leak is what let 145 controllers accumulate unnoticed.
  fixture_sweep_stale || {
    printf '  ❌ fixture-hermetic: a fixture of a previous run survived the sweep — refusing to add more fixtures to a box that is already leaking\n' >&2
    exit 2
  }
  # shellcheck disable=SC2064
  trap 'fixture_teardown' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  # ⛔ HUP TOO. A cancelled CI step, a closed terminal and the driver's own HUP handling all deliver
  # it; bash would run the EXIT trap anyway, but trapping it makes the exit STATUS say what happened
  # (129) instead of leaving it to an implicit path nobody asserted on. The contract suite pins the
  # whole trap set (H11) so a future edit cannot silently drop one.
  trap 'exit 129' HUP
}

fixture_teardown() {
  local rc=0 left
  fixture_reap_all || rc=1
  # ⛔ ASSERT THE INVARIANT; DO NOT ASSUME IT. Everything above speaks about ids the ledger RECORDED,
  # so a fixture the ledger never caught would still leave a GREEN teardown over a live process — the
  # false PASS this file exists to close, one layer up (#3416: a reaper is not a leak guard if its
  # only witness is its own bookkeeping). This reads the process table for THIS run's own temp dir.
  left="$(fixture_run_survivors "$FIXTURE_TMP_TO_REMOVE" 2>/dev/null)"
  if [ -n "$left" ]; then
    rc=1
    printf '  ❌ FIXTURE LEAK: %s process(es) are still executing from the fixture dir of this run (%s):\n' \
      "$(printf '%s\n' "$left" | grep -c .)" "$FIXTURE_TMP_TO_REMOVE" >&2
    printf '%s\n' "$left" | sed 's/^/       /' >&2
  fi
  [ -n "$FIXTURE_TMP_TO_REMOVE" ] && rm -rf "$FIXTURE_TMP_TO_REMOVE"
  # A CLEAN teardown leaves NOTHING to find, so the durable ledger goes too. A DIRTY one KEEPS it, on
  # purpose: that file is the only thing that can name a survivor to the next run.
  if [ "$rc" -eq 0 ] && [ -n "$FIXTURE_RUN_LEDGER" ]; then rm -f "$FIXTURE_RUN_LEDGER"; fi
  # A leak is a suite FAILURE, and the EXIT trap is the only place that can still say so: the
  # suite's own verdict was computed before its fixtures died. `exit` from an EXIT trap sets the
  # final status, which is what CI and `run-bash-shards.sh` read.
  [ "$rc" -eq 0 ] || exit 1
  return 0
}
