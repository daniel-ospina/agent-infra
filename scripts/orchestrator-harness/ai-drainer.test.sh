#!/usr/bin/env bash
# ai-drainer.test.sh — the guard and TOP-UP regressions for scripts/orchestrator-harness/ai-drainer.sh.
#
# WHAT THIS SUITE IS FOR. The drainer is a SCHEDULED DISPATCHER, and every one of its properties fails
# in the expensive direction if it breaks:
#   * no top-up            → one lane per tick while a 34-PR backlog waits (the #2639 shape);
#   * top-up with no bound → an unbounded tick forks a box into swap (the #1985 shape);
#   * no lock              → two ticks each dispatch the full remainder, and every tick exits 0;
#   * a lane outliving the tick counted as a blocker → the box drains one lane per 20 min for ever;
#   * a refusal counted as a completed lane → every tick reports DONE while no agent ever ran;
#   * no memory/swap guard → a lane starts on a box already at its floor (or, on a cell with NO swap,
#                            the drainer skips every tick and is inert);
#   * a slice cursor that advances per TICK → N lanes in one tick all work the same six PRs.
# Each arm drives the REAL script (no reimplementation), with a fake dispatcher and injected probe
# values, so the arm tests the shipped code path rather than a copy of it.
#
# ⛔ THE TWO ARMS THAT MATTER MOST:
#   * NON-VACUITY — the top-up loop is REMOVED (`n=1`, injected at the `topup-loop` marker) and arm (a)
#     MUST fail there. A top-up test that still passes with the top-up deleted tests nothing.
#   * ARM (b) — a lane outliving its tick must NOT block the next tick's top-up, and must still be
#     COUNTED. That pair is the whole correction of #2639's lock scope: blocking = starvation,
#     not-counting = over-dispatch.
set -uo pipefail

# ── DISK ADMISSION IS NEUTRALISED FOR THIS SUITE (agent-infra#3395's census, its "J" arm) ────
# This suite DRIVES the provision seam through a shipped caller (`ai-drainer.sh` → the lane
# provisioner), so without these four terms its outcome would be decided by the HOST's free space:
# green on a roomy runner, red on a full one. All four are required, and they must be EXPORTED (a
# bare assignment is a shell variable, not the environment; TREE defaults to 350 MB when unstated).
# A case that wants a different floor sets it on that command's own `env` prefix.
#
# ⛔ THE SAME IS TRUE OF THE DRAINER'S DISK TERM (agent-infra#2159), AND IT NEEDS NO FIFTH TERM: the
# three lane terms are 0 here, so the predicate returns `need = max(0,0) + 0 = 0`, and an explicit 0
# DISABLES the term (`disk=off` on the line). Every arm therefore plans from cores and memory, exactly
# as before the term existed — which is what the `(e4)`/`(e5)`/`(e6)` rows assert. An arm about the
# term itself states its own numbers (`RUN_DISK_FREE_MB`/`RUN_DISK_LANE_NEED_MB`/`RUN_DISK_MIN_FREE_MB`),
# or hands the terms back to the module with `RUN_DISK_TERMS_UNSET=1` so its CLASSIFICATION is what is
# under test. ⛔ AND THE FOUR NON-VACUITY ARMS RUN MUTANT COPIES FROM `$ROOT`, where no `spawn-gate.sh`
# sits beside the script — so the drainer must DEGRADE (a named NOTE, cores+memory) rather than fail
# closed on an unavailable predicate, or those arms dispatch nothing and prove nothing.
export DISK_MIN_FREE_MB=1 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0

# ⛔ AND THE QUEUE LENGTH IS NEUTRALISED THE SAME WAY (agent-infra#4473). `ai-drainer.sh` filters the
# slice ring by the open-PR count, read through `spawn-gate.sh`'s bounded `land_backlog_open` when
# `OPEN_PRS` is unstated. Arms (l), (m) and (e3c) hand-roll their own `env` instead of going through
# `_drainer_env`, so without this EXPORT they reach the NETWORK from inside a tick and the ring is
# filtered by whatever the REAL queue happens to be — measured here as `free_windows=1` and one lane
# dispatched where the arm asserted three. That is the same hermeticity defect #3342 already paid for
# once (a live repo read deciding a fixture's arm), so it is closed at the suite level rather than arm
# by arm. 1000 is longer than any window at any shipped `SLICE_TOTAL`, i.e. the filter is a NO-OP here
# unless an arm states a shorter queue; an arm that wants the MEASURED path sets `RUN_NO_OPEN_PRS=1`,
# which emits an explicitly EMPTY `OPEN_PRS` (`${…:-default}` cannot express "absent").
export OPEN_PRS="${OPEN_PRS:-1000}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRAINER="${DRAINER:-$HERE/ai-drainer.sh}"
LAUNCHER="$HERE/multi-repo-controller.sh"
[ -f "$DRAINER" ] || { echo "ai-drainer.test: no drainer at $DRAINER" >&2; exit 2; }
# ⛔ THE PLATFORM IS PINNED, NOT INHERITED. The swap arm is a DIFFERENT GATE per platform (a `SwapFree`
# floor on Linux, a kernel pressure level on Darwin), so an arm that let `uname -s` decide would test a
# different gate on the operator's Mac than on a cell — and would read the LIVE box's pressure on the
# way. Linux is the default because that is the branch every cell runs and the one the swap-floor arms
# are about; the Darwin arms set `DRAINER_OS=Darwin` explicitly. An explicit value in the caller's env
# still wins.
DRAINER_OS="${DRAINER_OS:-Linux}"; export DRAINER_OS

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1${3:+ — $3}"; fi; }

ROOT="$(mktemp -d)" || exit 1
cleanup() {
  # Bounded: kill only pids THIS test recorded, never a pattern-matched population.
  [ -f "$ROOT/pids" ] && while read -r p; do [ -n "$p" ] && kill "$p" 2>/dev/null; done <"$ROOT/pids"
  rm -rf "$ROOT"
}
trap cleanup EXIT

# ── a fixture seed repo: the drainer branches each lane's worktree from SEED_REF ───────────────
SEED="$ROOT/seed"
mkdir -p "$SEED"
git -C "$SEED" init -q >/dev/null 2>&1
git -C "$SEED" -c user.email=t@t -c user.name=t commit -q --allow-empty -m seed >/dev/null 2>&1
SEED_REF="$(git -C "$SEED" rev-parse HEAD)"

# ── the fake lane, and the fake dispatcher ────────────────────────────────────────────────────
# ⛔ THE FAKE LANE IS CALLED `nonblocking-dispatch.sh`, DELIBERATELY. The census counts a lane by ARGV
# SHAPE (`_counts_as_lane`), because both shipped dispatchers record the pid of a backgrounded subshell
# whose command line is `bash …/nonblocking-dispatch.sh …` (`pi` is its CHILD). A fixture named
# `sleep` would be invisible to the very census the arms are about — and a lane nobody counts is the
# defect the arms exist for, not a test convenience.
cat >"$ROOT/nonblocking-dispatch.sh" <<'LANE_EOF'
#!/usr/bin/env bash
# <secs> <rc|none> <rc-file>
sleep "${1:-0}"
[ "${2:-0}" = "none" ] || printf '%s\n' "${2:-0}" > "$3"
LANE_EOF
chmod +x "$ROOT/nonblocking-dispatch.sh"

# The dispatcher contract: write `$O/bg/<name>.pid` (a live lane) and, unless told otherwise,
# `$O/bg/<name>.rc` when the lane ends. Those are the two files the census and the verdict depend on.
#   FAKE_LANE_SECS      how long the lane lives (0 = a lane that is already gone)
#   FAKE_RC             the exit status the lane records (default 0; "none" = write no status file)
#   FAKE_NO_PIDFILE     write no pidfile at all (the "dispatcher returned, lane untrackable" shape)
#   FAKE_DISPATCH_SLEEP seconds the DISPATCHER itself blocks (widens the window for the signal arm)
DISPATCH="$ROOT/dispatch.sh"
cat >"$DISPATCH" <<'DISPATCH_EOF'
#!/usr/bin/env bash
set -u
NAME="$1"; WT="$2"; BRIEF="$3"
O="${O:?}"; D="$O/bg"; mkdir -p "$D"
printf '%s\n' "$(cd "$WT" && pwd)" > "$D/$NAME.wt"
[ "${FAKE_DISPATCH_SLEEP:-0}" = "0" ] || sleep "${FAKE_DISPATCH_SLEEP:-0}"
if [ "${FAKE_NO_PIDFILE:-0}" = "1" ]; then exit 0; fi
bash "$(dirname "$0")/nonblocking-dispatch.sh" "${FAKE_LANE_SECS:-0}" "${FAKE_RC:-0}" "$D/$NAME.rc" &
echo "$!" > "$D/$NAME.pid"
exit 0
DISPATCH_EOF
chmod +x "$DISPATCH"

# One drainer invocation's environment, hermetically scoped. Every path is inside $ROOT, so nothing
# here can touch the live fleet's state dirs even when this runs on the operator's box — and every
# PROBE is injected, because a suite that reads the host's memory/load reports the host's health.
#   RUN_TARGET      pin the target (TARGET_LANES) — arms that assert exact counts use this
#   RUN_NCPU        cores the formula sees                       default 4
#   RUN_MEM         available memory (MB) the formula sees        default 8192
#   RUN_LOAD        1-min load ×100 the formula sees              default 100 (= 1.00)
#   RUN_SWAP        free swap MB   ·  RUN_SWAP_TOTAL  total swap MB (0 = this box has NO swap)
#   RUN_DRAINER_OS  the platform arm to exercise          default: Linux (the CELLS' arm, and the one
#                   this suite's swap-floor arms are about). Set `Darwin` for the Darwin arm — the
#                   seam exists so NO arm depends on the box it runs on, in either direction.
#   RUN_PRESSURE    the Darwin `kern.memorystatus_vm_pressure_level` to assume (1|2|4|unreadable)
#   RUN_MAX_PRESSURE  MAX_MEM_PRESSURE_LEVEL (the Darwin refuse-at threshold)
#   RUN_WT_MOD      worker-terminal.sh for the launcher census     default: a path that does not exist
#   RUN_DISK_FREE_MB   DISK_FREE_MB — the free-disk PROBE seam (agent-infra#2159). Stated ⇒ used for the
#                   plan AND for the in-loop re-ask, so an arm that injects it is hermetic.
#   RUN_DISK_LANE_NEED_MB  DISK_LANE_NEED_MB — the per-lane requirement. `0` DISABLES the disk term.
#   RUN_DISK_MIN_FREE_MB   DISK_MIN_FREE_MB — the floor the ceiling subtracts (suite default 1).
#   RUN_SPAWN_GATE_MOD  the module carrying the disk predicate   default: this directory's
#                   spawn-gate.sh — the REAL one, so the suite exercises the shipped predicate rather
#                   than a stub of it. Point it at a counter stub to model a disk that MOVES mid-tick.
#   RUN_NO_SPAWN_GATE_MOD  1 ⇒ NO module at all (the mutant-copy shape). A distinct flag because
#                   `${VAR:-default}` cannot express "explicitly empty" — see `_drainer_env`.
#   RUN_LO_MOD      live-ownership.sh (the cwd witness, #2800)     default: resolved by the drainer
#   RUN_LO_CWD_PROBE  the probe COMMAND lo_cwd_rows uses (ls / lsof)  default: resolved by the module
#                   (a counting stub pins "one probe per removal", #2800 review round 2)
#   RUN_CWD         the CWD one arm runs the drainer from          default: this suite's own CWD
#                   (for the #3882 glob arm: the token split must not pathname-expand, and that can
#                   only be OBSERVED from a CWD that holds lane-shaped filenames)
_drainer_env() { # <tag> → echoes the env assignments, one per line (callers use `env`)
  local o="$ROOT/o-$1" ai="$ROOT/ai-$1"
  # ⛔ THE DISK TERMS ARE EMITTED EXPLICITLY, AND THEY CAN ALSO BE HANDED BACK TO THE MODULE.
  # The suite exports `DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0` at the top so its
  # verdict never depends on the host, and `0` is a STATED value the predicate honours — so the default
  # here reproduces that neutralisation rather than inheriting whatever the operator's shell carries.
  # `RUN_DISK_TERMS_UNSET=1` emits them EMPTY instead, which `is_limit` rejects, so the module derives
  # its own class defaults: that is the ONLY way an arm can exercise the classification (and the only
  # way "2,064 MB, not the 8,144 repo-blind worst case" can be falsified).
  local _dt="${RUN_DISK_TREE_MB:-${DISK_LANE_TREE_MB:-0}}"
  local _ds="${RUN_DISK_SELF_MB:-${DISK_LANE_SELF_MB:-0}}"
  local _dr="${RUN_DISK_RESERVE_MB:-${DISK_LANE_RESERVE_MB:-0}}"
  if [ "${RUN_DISK_TERMS_UNSET:-0}" = 1 ]; then _dt=""; _ds=""; _dr=""; fi
  # `RUN_SPAWN_GATE_MOD` cannot express "explicitly empty" through `${…:-default}` (an empty value is
  # treated as unset, so the default wins) — and "empty" is a STATE this suite must be able to test:
  # it is the shape of every mutant copy run out of `$ROOT`, which has no module beside it.
  local _sg="$HERE/spawn-gate.sh"
  [ -n "${RUN_SPAWN_GATE_MOD:-}" ] && _sg="$RUN_SPAWN_GATE_MOD"
  [ "${RUN_NO_SPAWN_GATE_MOD:-0}" = 1 ] && _sg=""
  # The channel: the fixture seed by default, `RUN_FLEET_REPO` to name one, and `RUN_NO_FLEET_REPO=1` for
  # "nothing configured" — a state the drainer must REFUSE by name rather than resolve to a lane checkout.
  local _fleet_v="${RUN_FLEET_REPO:-$SEED}"
  [ "${RUN_NO_FLEET_REPO:-0}" = 1 ] && _fleet_v=""
  # THE QUEUE THE RING IS FILTERED BY (agent-infra#4473). An injected reading IS the reading, so no arm
  # ever reaches the network from inside a tick; 1000 is longer than any window, i.e. the filter is a
  # NO-OP unless an arm says otherwise — the same "unstated ⇒ unchanged behaviour" contract every other
  # probe seam here keeps. `RUN_NO_OPEN_PRS=1` exercises the MEASURED path (it must be expressible as
  # "absent", which `${…:-default}` cannot do — the same reason `RUN_NO_SPAWN_GATE_MOD` exists).
  local _oprs="${RUN_OPEN_PRS:-1000}"
  [ "${RUN_NO_OPEN_PRS:-0}" = 1 ] && _oprs=""
  mkdir -p "$o/bg" "$ai"
  printf '%s\n' \
    "O=$o" "AI=$ai" "DISPATCH=$DISPATCH" "SEED_REPO=${RUN_SEED_REPO:-$SEED}" "SEED_REF=${RUN_SEED_REF:-$SEED_REF}" \
    "TARGET_LANES=${RUN_TARGET:-}" "MAX_LANES=${RUN_MAX_LANES:-}" \
    "NCPU=${RUN_NCPU:-4}" "MEM_AVAIL_MB=${RUN_MEM:-8192}" "LOAD1_100=${RUN_LOAD:-100}" \
    "SWAP_TOTAL_MB=${RUN_SWAP_TOTAL:-9999}" "SWAP_FREE_MB=${RUN_SWAP:-9999}" \
    "DRAINER_OS=${RUN_DRAINER_OS:-Linux}" "MEM_PRESSURE_LEVEL=${RUN_PRESSURE:-}" \
    "MAX_MEM_PRESSURE_LEVEL=${RUN_MAX_PRESSURE:-}" \
    "WT_MOD=${RUN_WT_MOD:-$ROOT/no-such-worker-terminal.sh}" \
    "PROC_ROOT=${RUN_PROC_ROOT:-/proc}" "WTL=${RUN_WTL:-}" \
    "LO_MOD=${RUN_LO_MOD:-}" \
    "LO_CWD_PROBE=${RUN_LO_CWD_PROBE:-}" \
    "DISK_FREE_MB=${RUN_DISK_FREE_MB:-}" "DISK_LANE_NEED_MB=${RUN_DISK_LANE_NEED_MB:-}" \
    "DISK_MIN_FREE_MB=${RUN_DISK_MIN_FREE_MB:-${DISK_MIN_FREE_MB:-1}}" \
    "DISK_LANE_TREE_MB=${_dt}" "DISK_LANE_SELF_MB=${_ds}" "DISK_LANE_RESERVE_MB=${_dr}" \
    "SPAWN_GATE_MOD=${_sg}" \
    "LANE_TIMEOUT=${RUN_LANE_TIMEOUT:-60}" "PS=${RUN_PS:-ps}" \
    "SLICE_WIDTH=${RUN_SLICE_WIDTH:-10}" "SLICE_TOTAL=${RUN_SLICE_TOTAL:-70}" "OPEN_PRS=${_oprs}" \
    "FAKE_LANE_SECS=${FAKE_LANE_SECS:-0}" "FAKE_RC=${FAKE_RC:-0}" "FAKE_NO_PIDFILE=${FAKE_NO_PIDFILE:-0}" \
    "FLEET_REPO=${_fleet_v}" "CAPACITY_MOD=${RUN_CAPACITY_MOD:-}" "CAP_EXPECTED_BOXES=${RUN_EXPECTED:-}" \
    "FAKE_DISPATCH_SLEEP=${FAKE_DISPATCH_SLEEP:-0}" \
    "RC_GRACE_S=${RUN_RC_GRACE:-2}" \
    "DRAINER_UID=${RUN_DRAINER_UID:-}" "DRAINER_BOX_LIB=${RUN_DRAINER_BOX_LIB:-}" \
    "DISPATCH=${RUN_DISPATCH:-$DISPATCH}"
  return 0
}
run_drainer_bg() { # <tag>
  local tag="$1" line
  local -a envs
  envs=()
  while IFS= read -r line; do envs+=("$line"); done < <(_drainer_env "$tag")
  env -u SWAP_FREE_MB -u SWAP_TOTAL_MB "${envs[@]}" bash "$DRAINER" >/dev/null 2>&1 &
  echo "$!" >>"$ROOT/pids"
  LAST_O="$ROOT/o-$tag"; LAST_AI="$ROOT/ai-$tag"
}
run_drainer_fg() { # <tag> [drainer-path] → sets LAST_RC
  local tag="$1" script="${2:-$DRAINER}" line
  local -a envs
  envs=()
  while IFS= read -r line; do envs+=("$line"); done < <(_drainer_env "$tag")
  # ⛔ THE OPERATOR'S `REPO` MUST NOT DECIDE THIS SUITE'S CHANNEL (fresh review round 7). The drainer's own
  # default chain is `FLEET_REPO -> REPO -> (refuse)`, and a lane shell routinely exports `REPO` for its
  # own work; inheriting it made (f3) read a REAL fleet channel instead of the fixture's originless seed.
  ( cd "${RUN_CWD:-.}" && env -u REPO -u SWAP_FREE_MB -u SWAP_TOTAL_MB "${envs[@]}" bash "$script" ) >/dev/null 2>&1
  LAST_RC=$?
  LAST_O="$ROOT/o-$tag"; LAST_AI="$ROOT/ai-$tag"
  return 0
}
wait_for_path() { # <path> <tenths>
  local i=0
  while [ "$i" -lt "$2" ]; do [ -e "$1" ] && return 0; sleep 0.2; i=$((i + 1)); done
  return 1
}
dispatched() { # <log> → the number of DISPATCHED lines (0 when the log does not exist)
  local n
  n="$(grep -c 'DISPATCHED:' "$1" 2>/dev/null)"
  printf '%s' "${n:-0}"
}
# Every probe/default seam this suite can set, cleared between arms: an arm that inherited the
# previous arm's `RUN_SWAP=unreadable` would fail for a reason that has nothing to do with what it
# asserts (measured during development: nine arms went red off one leaked seam).
reset_run() {
  RUN_TARGET=; RUN_MAX_LANES=; RUN_NCPU=; RUN_MEM=; RUN_LOAD=; RUN_SWAP=; RUN_SWAP_TOTAL=
  RUN_LANE_TIMEOUT=; RUN_SLICE_WIDTH=; RUN_SLICE_TOTAL=; RUN_RC_GRACE=; RUN_WT_MOD=; RUN_PS=; RUN_CWD=
  RUN_OPEN_PRS=; RUN_NO_OPEN_PRS=0; RUN_CAPACITY_MOD=; RUN_EXPECTED=
  RUN_DRAINER_OS=; RUN_PRESSURE=; RUN_MAX_PRESSURE=
  RUN_FLEET_REPO=; RUN_NO_FLEET_REPO=0; RUN_SEED_REPO=; RUN_SEED_REF=; RUN_CAPACITY_MOD=; RUN_EXPECTED=
  RUN_PROC_ROOT=; RUN_WTL=
  RUN_FLEET_REPO=; RUN_NO_FLEET_REPO=0; RUN_SEED_REPO=; RUN_CAPACITY_MOD=; RUN_EXPECTED=
  RUN_LO_MOD=; RUN_LO_CWD_PROBE=
  RUN_DISK_FREE_MB=; RUN_DISK_LANE_NEED_MB=; RUN_DISK_MIN_FREE_MB=; RUN_SPAWN_GATE_MOD=
  RUN_DISK_TREE_MB=; RUN_DISK_SELF_MB=; RUN_DISK_RESERVE_MB=; RUN_DISK_TERMS_UNSET=0; RUN_NO_SPAWN_GATE_MOD=0
  FAKE_LANE_SECS=0; FAKE_RC=0; FAKE_NO_PIDFILE=0; FAKE_DISPATCH_SLEEP=0
  RUN_DRAINER_UID=; RUN_DRAINER_BOX_LIB=; RUN_DISPATCH=
}
# A lane-shaped live process in $O/bg, so the CENSUS sees it. A pidfile alone is not enough (the
# census checks the command line, and it is right to).
plant_lane() { # <tag> <slot> → echoes the pid
  local o="$ROOT/o-$1"
  bash "$ROOT/nonblocking-dispatch.sh" 60 0 /dev/null &
  local p=$!
  echo "$p" >>"$ROOT/pids"
  printf '%s' "$p" >"$o/bg/seed-lane-$2.pid"
  printf '%s' "$p"
}
# A `ps` for the CENSUS-CLAMP arms (agent-infra#3882). The clamp reads the box's live lane processes,
# so it is a PROBE like memory or load and must be INJECTED — a suite that read the host's process table
# would report the host's fleet (39 lane-shaped processes on the operator's Mac) and the arms would
# assert different things on a Mac than on a quiet cell.
#   `-A`        → a FIXED population: <n> lane-shaped rows, plus one shell whose argv NAMES a
#                 lane script without being one (inside a `case` pattern, so the token is
#                 `*nonblocking-dispatch.sh*)` — the exact shape a substring predicate counts and this
#                 one must not), plus one plain shell that is not a lane at all. Every row is `<pid>
#                 <ppid> <command>` because the probe counts lane ROOTS (a lane's `pi` child is the same
#                 lane); `pair` makes each lane TWO rows — the `bash …/lane.sh` wrapper and its `pi`
#                 child — which is what the box actually runs;
#   `-p <pid>`  → delegates to the REAL ps, because `_census_dispatcher` reads a live lane's argv that
#                 way and every other arm in this suite depends on it answering.
# <n> may also be `empty` (a `ps` that "succeeds" and prints nothing — the UNREADABLE case) or `fail`.
fake_ps() { # <path> <n|empty|fail> [pair]
  local p="$1" n="$2" shape="${3:-flat}"
  cat >"$p" <<PS_EOF
#!/usr/bin/env bash
case "\$*" in *"-p "*) exec ps "\$@" ;; esac
case "$n" in
  fail)  exit 1 ;;
  empty) exit 0 ;;
esac
i=0
while [ "\$i" -lt $n ]; do
  if [ "$shape" = "pair" ]; then
    printf '%s 1 /bin/bash /opt/orch/lane.sh %s\n' "\$((100000 + 2*i))" "\$i"
    printf '%s %s /usr/local/bin/pi -p --provider deepseek brief-%s\n' "\$((100001 + 2*i))" "\$((100000 + 2*i))" "\$i"
  else
    printf '%s 1 /usr/local/bin/pi -p --provider deepseek --model deepseek-flash brief-%s\n' "\$((100000 + i))" "\$i"
  fi
  i=\$((i + 1))
done
printf '%s\n' "100998 1 /bin/zsh -c 'case x in *nonblocking-dispatch.sh*) : ;; esac'"
printf '%s\n' "100999 1 /bin/zsh -l"
PS_EOF
  chmod +x "$p"
}

echo "== ai-drainer top-up =="

reset_run
# ── ARM (a): 0 ALIVE + TARGET 3 → 3 LANES, on three DIFFERENT slices ─────────────────────────
# This is the arm the non-vacuity mutation must break. The three offsets are the other half: a top-up
# that starts three lanes on ONE slice triples the work on the same six PRs.
RUN_TARGET=3 FAKE_LANE_SECS=10
run_drainer_fg a
n_a="$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(a) 0 alive + target 3 → 3 lanes dispatched" '[ "${n_a:-0}" -eq 3 ]' "dispatched=$n_a — $(grep -c START: "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) tick(s)"
check "(a) the tick exits 0" '[ "$LAST_RC" -eq 0 ]' "rc=$LAST_RC"
check "(a) the three lanes took THREE distinct slice offsets" \
  '[ "$(sed -n "s/.*slice-offset=\([0-9]*\).*/\1/p" "$LAST_AI/logs/ai-drainer.log" | sort -u | wc -l | tr -d " ")" -eq 3 ]' \
  "$(sed -n 's/.*slice-offset=\([0-9]*\).*/\1/p' "$LAST_AI/logs/ai-drainer.log" | tr '\n' ' ')"
check "(a) the START line states the reasoning (target=… alive=… dispatching N)" \
  'grep -q "START: target=3 (PINNED by TARGET_LANES) alive=0 .* dispatching 3 " "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | head -1)"
check "(a) the cursor advanced PER LANE (3, not 1)" \
  '[ "$(cat "$LAST_AI/state/drainer-slice" 2>/dev/null)" = "3" ]' \
  "cursor=$(cat "$LAST_AI/state/drainer-slice" 2>/dev/null)"
check "(a) each lane has its OWN brief file, and drainer-brief.md is the latest" \
  '[ "$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null | wc -l | tr -d " ")" -eq 3 ] && [ -f "$LAST_AI/state/drainer-brief.md" ]'

reset_run
# ── ARM (a2): 2 ALIVE + TARGET 3 → exactly 1 MORE ────────────────────────────────────────────
RUN_TARGET=3 FAKE_LANE_SECS=0
o="$ROOT/o-a2b"; ai="$ROOT/ai-a2b"; mkdir -p "$o/bg" "$ai"
plant_lane a2b 1 >/dev/null; plant_lane a2b 2 >/dev/null
run_drainer_fg a2b
n_a2b="$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(b) 2 alive + target 3 → exactly 1 lane dispatched" '[ "${n_a2b:-0}" -eq 1 ]' "dispatched=$n_a2b"
check "(b) …and the START line reports alive=2" \
  'grep -q "alive=2 (" "$LAST_AI/logs/ai-drainer.log"' "$(grep START: "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── ARM (a3): AT TARGET → ZERO DISPATCHED, AND THAT IS NOT AN ERROR ───────────────────────────
o="$ROOT/o-a3"; ai="$ROOT/ai-a3"; mkdir -p "$o/bg" "$ai"
RUN_TARGET=3
plant_lane a3 1 >/dev/null; plant_lane a3 2 >/dev/null; plant_lane a3 3 >/dev/null
run_drainer_fg a3
check "(c) 3 alive + target 3 → 0 lanes dispatched" '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ]'
check "(c) …and the tick exits 0 (a full box is not a failure)" '[ "$LAST_RC" -eq 0 ]' "rc=$LAST_RC"
check "(c) …and it says WHY, with the same arithmetic a dispatch would print" \
  'grep -q "SKIP: nothing to add — target=3 .* alive=3 " "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "SKIP: nothing to add" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(c) a skipping tick still refreshes the beat (idle ≠ dead)" '[ -f "$LAST_AI/state/ai-drainer.beat" ]'

reset_run
# ── ARM (b): A LANE OUTLIVING ITS TICK NEITHER BLOCKS NOR HIDES FROM THE NEXT TICK ───────────
# ⛔ TWO ASSERTIONS, AND BOTH ARE THE POINT:
#   * the FIRST tick releases its lock while its lanes are STILL RUNNING (the #2639 lock scope is
#     gone — holding it for a lane's lifetime is what made a 20-min tick dispatch once an hour);
#   * the SECOND tick COUNTS them (alive=3) and dispatches the remainder (0 here), and a THIRD tick
#     after one dies dispatches exactly 1. Blocking would give "SKIP: drainer already running" for
#     ever; not counting would give 3 more lanes on a box that already has 3.
o="$ROOT/o-b"; ai="$ROOT/ai-b"; mkdir -p "$o/bg" "$ai"
RUN_TARGET=3 FAKE_LANE_SECS=40 RUN_SLICE_TOTAL=70
run_drainer_fg b
check "(d) the first tick dispatched 3 lanes that are STILL ALIVE" \
  '[ "$(dispatched "$ai/logs/ai-drainer.log")" -eq 3 ] && [ "$(ls "$o"/bg/*.pid 2>/dev/null | wc -l | tr -d " ")" -ge 3 ]' \
  "dispatched=$(dispatched "$ai/logs/ai-drainer.log")"
live_pids="$(cat "$o"/bg/ai-drain-*.pid 2>/dev/null | tr -d '\n')"
check "(d) the lock is RELEASED while the lanes still work (the tick does not wait)" \
  '[ ! -d "$ai/state/ai-drainer.lock" ]' "lock still held"
check "(d) …and its worktrees were LEFT, not destroyed" \
  '[ "$(ls -d "$ai"/wt-drainer-ai-drain-* 2>/dev/null | grep -vc "\.lane-pid$")" -eq 3 ]' \
  "$(ls -d "$ai"/wt-drainer-ai-drain-* 2>/dev/null | grep -v '\.lane-pid$' | wc -l | tr -d " ")"
run_drainer_fg b                     # SAME state dir + same $O: the lanes are the box's, not the tick's
check "(d) the next tick is NOT blocked by them, and counts them (alive=3)" \
  'grep -q "SKIP: nothing to add .* alive=3 " "$ai/logs/ai-drainer.log" && ! grep -q "SKIP: drainer already running" "$ai/logs/ai-drainer.log"' \
  "$(grep -E "SKIP:" "$ai/logs/ai-drainer.log" | tail -2 | tr '\n' ' ')"
check "(d) …and dispatched nothing more (no over-dispatch on a full box)" \
  '[ "$(dispatched "$ai/logs/ai-drainer.log")" -eq 3 ]' "dispatched=$(dispatched "$ai/logs/ai-drainer.log")"
first_lane="$(cat "$o"/bg/ai-drain-*.pid 2>/dev/null | head -1 | tr -dc '0-9')"
# The fixture stands in for a lane that FINISHED: it records its status, then its pid goes. (A lane
# KILLED with no status is a different arm — (g)/(h) — and it must not make this one fail.)
for _rf in "$o"/bg/ai-drain-*.pid; do
  [ "$(tr -dc '0-9' <"$_rf")" = "$first_lane" ] && printf '0\n' >"${_rf%.pid}.rc"
done
kill "$first_lane" 2>/dev/null; wait "$first_lane" 2>/dev/null; sleep 0.6
run_drainer_fg b                     # one lane gone → the box has room for exactly one
check "(d) after ONE lane dies the next tick tops up by exactly 1" \
  '[ "$(dispatched "$ai/logs/ai-drainer.log")" -eq 4 ]' "dispatched=$(dispatched "$ai/logs/ai-drainer.log")"
check "(d) …and it settled the dead lane's status (rc=0 → DONE)" \
  'grep -q "DONE: lane ai-drain-.* finished rc=0" "$ai/logs/ai-drainer.log"' \
  "$(grep -E "DONE|FAIL" "$ai/logs/ai-drainer.log" | tail -2 | tr '\n' ' ')"
FAKE_LANE_SECS=0

# ── THE CAPACITY FORMULA: cpu ceiling, memory ceiling, load arm, and NO SWAP ────────────────
# (Every value below is INJECTED — the formula is arithmetic on its inputs, so the arms are exact.)
reset_run
# ── (e1) NO SWAP ON THE BOX IS NOT ZERO CAPACITY ──────────────────────────────────────────────
# The defect: a cell ships with NO swap, `SwapFree` reads 0, and `0 < 700` skipped EVERY tick on
# EVERY cell — an installed job that never dispatched and exited 0, so nothing was red.
RUN_TARGET= FAKE_LANE_SECS=0 RUN_SWAP_TOTAL=0 RUN_SWAP=0 RUN_NCPU=4 RUN_MEM=8192 RUN_LOAD=100
run_drainer_fg e1
check "(e) a box with NO swap still dispatches (absent ≠ exhausted)" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(e) …and the log NAMES the reading (swap=none, floor not applicable)" \
  'grep -q "swap=none (this box has no swap — the floor does not apply)" "$LAST_AI/logs/ai-drainer.log"'

reset_run
# ── (e2) SWAP THAT EXISTS AND IS BELOW THE FLOOR STILL REFUSES — **THE LINUX ARM** ──────────
# This is the arm the floor is FOR, and it must survive: a Linux box has a fixed swap partition, where
# `SwapFree` IS headroom. ⛔ IT RUNS THE **MEASURED** DARWIN NUMBERS ON PURPOSE (412MB of 3072MB, the
# 2026-10-29 reading) so that it and (e2b) are a CONTROLLED PAIR: same fixtures, same target, and the
# ONLY difference between the two runs is `DRAINER_OS`. A pair with different fixtures would not be
# evidence that the PLATFORM is what moved the verdict — only that two unrelated arms disagree.
RUN_DRAINER_OS=Linux RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2
check "(e2) LINUX: the measured 412MB of 3072MB < the 700MB floor → SKIP, exit 0, nothing dispatched" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "SKIP: swap 412MB < 700MB floor (of 3072MB)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "SKIP|DISPATCHED" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (e2b) THE DARWIN ARM: A LOW FREE-SWAP FIGURE DOES NOT REFUSE (the measured false refusal) ─
# MEASURED 2026-10-29 on the operator's Mac: `sysctl vm.swapusage` read
# `total = 3072.00M used = 2659.94M free = 412.06M` while `kern.memorystatus_vm_pressure_level` read
# **1 = normal** and `memory_pressure -Q` read **52%** free — and the OLD floor skipped every tick on
# that reading. Darwin's `total` is the SUM of the swap FILES the kernel has grown so far (three 1 GiB
# files, created 26 Oct 13:55, 26 Oct 14:28 and 28 Oct 19:29), so `free = total − used` is low because
# the kernel GREW the file, not because the box cannot take a lane. (e2) and (e2b) run THESE SAME
# NUMBERS at the same target, and the ONLY difference is `DRAINER_OS`.
RUN_DRAINER_OS=Darwin RUN_PRESSURE=1 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2b
check "(e2b) DARWIN: free swap 412MB/3072MB with pressure=NORMAL dispatches (no swap floor)" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ] && ! grep -q "SKIP: swap" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC · $(grep -E "SKIP|START" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(e2b) …and it NAMES the Darwin reading instead of the floor" \
  'grep -q "swap=412MB/3072MB (darwin: kernel-grown on demand, not a floor) pressure=normal" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (e2c) THE DARWIN ARM IS A GATE, NOT A DELETION — the kernel's verdict must still refuse ──
# Removing a false refusal must not remove the refusal: a box the KERNEL says is critical takes no new
# lane, however much free memory the arithmetic claims.
RUN_DRAINER_OS=Darwin RUN_PRESSURE=4 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412 RUN_MEM=32768
run_drainer_fg e2c
check "(e2c) DARWIN: CRITICAL pressure refuses even with 32 GB free" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "SKIP: memory pressure critical" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC · $(grep -E "SKIP|START" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (e2d) THE THRESHOLD: the shipped default refuses at WARNING, and the seam moves it ───────
# MAX_MEM_PRESSURE_LEVEL=2 (default) is "refuse at warning and above"; 4 is "only at critical".
RUN_DRAINER_OS=Darwin RUN_PRESSURE=2 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2d
check "(e2d) DARWIN: WARNING at the default threshold (2) refuses" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "SKIP: memory pressure warning .* >= 2 " "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "SKIP" "$LAST_AI/logs/ai-drainer.log" | head -1)"
RUN_DRAINER_OS=Darwin RUN_PRESSURE=2 RUN_MAX_PRESSURE=4 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2e
check "(e2e) DARWIN: …and MAX_MEM_PRESSURE_LEVEL=4 lets that same WARNING through (seam honoured)" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
# An out-of-range threshold must not silently disable the arm, and the LOW end is the dangerous one: an
# accepted `1` would be "refuse at NORMAL pressure", i.e. a permanently closed gate that exits 0 — the
# exact latch this change removes. Both ends fall back to the shipped default and say so.
RUN_DRAINER_OS=Darwin RUN_PRESSURE=4 RUN_MAX_PRESSURE=9 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2f
check "(e2f) DARWIN: MAX_MEM_PRESSURE_LEVEL=9 (above critical) is REFUSED as a value, not obeyed" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "MAX_MEM_PRESSURE_LEVEL=.9. is not a threshold this arm can refuse at" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "WARN|SKIP" "$LAST_AI/logs/ai-drainer.log" | head -2 | tr '\n' ' ')"
# ⛔ THE LOW END IS THE ONE THAT MATTERS: `1` is the kernel's NORMAL level, so accepting it would refuse
# every box for ever while exiting 0. It must be rejected LOUDLY and the gate must still open.
RUN_DRAINER_OS=Darwin RUN_PRESSURE=1 RUN_MAX_PRESSURE=1 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2f2
check "(e2f2) DARWIN: MAX_MEM_PRESSURE_LEVEL=1 is REJECTED (it would refuse every box) — the gate still opens" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ] && grep -q "MAX_MEM_PRESSURE_LEVEL=.1. is not a threshold this arm can refuse at" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") · $(grep -E "WARN" "$LAST_AI/logs/ai-drainer.log" | head -1)"
# …and the same seam value on a box that IS critical must still refuse: rejecting the VALUE must not
# have disabled the arm (the ordered reading: the value fell back to 2, the level did the refusing).
RUN_DRAINER_OS=Darwin RUN_PRESSURE=4 RUN_MAX_PRESSURE=1 RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2f3
check "(e2f3) DARWIN: …and a REJECTED threshold still leaves a CRITICAL box refused" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "SKIP: memory pressure critical .* >= 2 " "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "SKIP" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (e2g) THE DARWIN ARM FAILS CLOSED WHEN ITS SIGNAL IS UNREADABLE ─────────────────────────
# A swap floor cannot stand in for the pressure level (that is the whole defect), so an unreadable
# level is NOT a skip and NOT an OK: it fails the tick and names itself.
RUN_DRAINER_OS=Darwin RUN_PRESSURE=unreadable RUN_TARGET=2 RUN_SWAP_TOTAL=3072 RUN_SWAP=412
run_drainer_fg e2g
check "(e2g) DARWIN: an unreadable pressure read FAILS the tick (no swap-floor fallback)" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "memory pressure could not be read on this Darwin box" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "DISPATCHED:" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC · $(grep -E "FAIL" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (e3) AN UNREADABLE PROBE FAILS CLOSED ───────────────────────────────────────────────────
# Not a skip and not an OK: a probe that cannot answer must not look like an idle box.
RUN_SWAP=unreadable
run_drainer_fg e3
check "(e3) an unreadable swap read FAILS the tick" '[ "$LAST_RC" -ne 0 ]' "rc=$LAST_RC"
check "(e3) …and says why, instead of skipping" \
  'grep -q "swap could not be read" "$LAST_AI/logs/ai-drainer.log"' "$(cat "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tr '\n' ' ')"
RUN_MEM=unreadable
run_drainer_fg e3b
check "(e3) an unreadable MEMORY read FAILS the tick" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "available memory could not be read" "$LAST_AI/logs/ai-drainer.log"' "rc=$LAST_RC"

reset_run
# ── (e3c) THE LINUX PROBES (the branch every CELL runs) ─────────────────────────────────────
# The cell is the box this job exists for, and its /proc parse is not what a macOS developer box
# executes. A fixture meminfo drives it here: MemAvailable 2048MB, SwapTotal 0 (a cell has NO swap).
reset_run
MEMINFO_FIX="$ROOT/meminfo"; cat >"$MEMINFO_FIX" <<'MI_EOF'
MemTotal:        8192000 kB
MemFree:          204800 kB
MemAvailable:    2097152 kB
Cached:           409600 kB
SwapTotal:             0 kB
SwapFree:              0 kB
MI_EOF
o="$ROOT/o-e3c"; ai="$ROOT/ai-e3c"; mkdir -p "$o/bg" "$ai"
O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  PROC_MEMINFO="$MEMINFO_FIX" WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=2 \
  NCPU=4 LOAD1_100=100 LANE_TIMEOUT=60 RC_GRACE_S=1 FAKE_LANE_SECS=0 \
  bash "$DRAINER" >/dev/null 2>&1; rc=$?
check "(e3c) a Linux /proc/meminfo fixture parses: MemAvailable 2048MB read, SwapTotal 0 = NO swap" \
  '[ "$rc" -eq 0 ] && grep -q "alive=0 .* swap=none" "$ai/logs/ai-drainer.log" && grep -q "dispatching 2 " "$ai/logs/ai-drainer.log"' \
  "rc=$rc · $(grep "START:" "$ai/logs/ai-drainer.log" 2>/dev/null | head -1)"
# The same fixture WITH swap: the pair is read from the same file, so the floor sees a real total.
sed 's/^SwapTotal:             0 kB/SwapTotal:         4096000 kB/; s/^SwapFree:              0 kB/SwapFree:           102400 kB/' \
  "$MEMINFO_FIX" >"$ROOT/meminfo-swap"
o="$ROOT/o-e3d"; ai="$ROOT/ai-e3d"; mkdir -p "$o/bg" "$ai"
O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  PROC_MEMINFO="$ROOT/meminfo-swap" WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=2 \
  NCPU=4 LOAD1_100=100 LANE_TIMEOUT=60 RC_GRACE_S=1 FAKE_LANE_SECS=0 \
  bash "$DRAINER" >/dev/null 2>&1; rc=$?
check "(e3d) the same file WITH swap 100MB of 4000MB → the floor applies and the tick SKIPS" \
  '[ "$rc" -eq 0 ] && grep -q "SKIP: swap 100MB < 700MB floor (of 4000MB)" "$ai/logs/ai-drainer.log"' \
  "rc=$rc · $(grep -E "SKIP|START" "$ai/logs/ai-drainer.log" 2>/dev/null | head -1)"

reset_run
# ── (e4) THE MEMORY CEILING STILL BINDS (the bound that may not be removed) ─────────────────
# 600MB available, 512MB floor → an 88MB pool → zero lanes at any LANE_MEM_MB ≥ 88.
RUN_MEM=600 RUN_NCPU=8 RUN_TARGET=
run_drainer_fg e4
check "(e4) a box below its memory floor dispatches NOTHING (mem bound intact)" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && [ "$LAST_RC" -eq 0 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(e4) …and names the memory ceiling in the reasoning" \
  'grep -q "mem=0 from mem_avail=600MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "nothing to add" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (e5) THE CPU CEILING IS DERIVED FROM CORES (2.5 × cores, the fleet's recorded ruling) ───
# 4 cores → 10; the slice clamp then holds it to 7 distinct windows (SLICE_TOTAL/SLICE_WIDTH), so
# two lanes never work the same PRs. Both numbers are asserted, in the same line.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_SLICE_TOTAL=70 RUN_SLICE_WIDTH=10
run_drainer_fg e5
check "(e5) 4 cores → cpu ceiling 10, clamped to the 7 distinct slices" \
  'grep -q "target=10 (cpu=10 mem=" "$LAST_AI/logs/ai-drainer.log" && grep -q "dispatching 7 " "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(e5) …and the clamp is STATED, not silent" \
  'grep -q "exceeds the 7 distinct slice(s)" "$LAST_AI/logs/ai-drainer.log"'

reset_run
# ── (e6) THE MEMORY TERM BINDS WHEN IT IS SMALLER THAN THE CPU TERM ─────────────────────────
# 8 cores → cpu 20; 2000MB → pool 1488 → usable 1116 → 2 lanes of 512MB. Memory wins: target=2.
RUN_NCPU=8 RUN_MEM=2000 RUN_TARGET=
run_drainer_fg e6
check "(e6) 8 cores / 2000MB → target 2 (memory binds, not cores)" \
  'grep -q "target=2 (cpu=20 mem=2" "$LAST_AI/logs/ai-drainer.log" && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ]' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1) dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── (e7) THE LOAD ARM REFUSES TO ADD WORK TO A SATURATED BOX (8 × cores) ────────────────────
RUN_NCPU=4 RUN_LOAD=3300 RUN_MEM=8192 RUN_TARGET=        # 33.00 load on 4 cores ≥ 8 × 4
run_drainer_fg e7
check "(e7) load ≥ 8×cores → nothing dispatched, and the line names the line" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "SKIP: load 33.00 >= 8x4 (32.00)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "SKIP" "$LAST_AI/logs/ai-drainer.log" | head -1)"
RUN_NCPU=4 RUN_LOAD=3100 RUN_TARGET=2                     # 31.00 < 32.00 → allowed
run_drainer_fg e7b
check "(e7) one notch under it (31.00 of 32.00) the tick DOES dispatch" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ]' "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── THE DISK TERM (agent-infra#2159) ─────────────────────────────────────────────────────────
# ⛔ THE REGRESSION THIS SECTION EXISTS FOR, VERBATIM FROM THE LIVE LOG (pi-cell-4, 2026-11-19
# 23:28:03Z): `START: target=22 … dispatching 7` on a box with 1.7 GB free, then
# `[disk-gate] REFUSED … DISK-NOHEADROOM … free=1.7GB, need=2.0GB`, then
# `FAIL: dispatcher refused … dispatched 0 of 7` and the UNIT WENT RED — for a box fact, on a target
# it could never reach. Arm (k2) is that exact reading.

# ── (k-real) THE PER-LANE NEED IS THE SHIPPED PREDICATE, AND IT IS 2,064 MB ON A HARNESS SEED ──
# Not 8,144 — that is `disk_worktree_need`, the repo-blind PRE-START worst case, and using it here
# would plan 1 lane where ~5 fit. This arm pins the number so a future "harmonise the two seams"
# change reddens it instead of silently quartering the box's lane count.
RUN_NCPU=16 RUN_MEM=16000 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500 RUN_DISK_FREE_MB=12000
RUN_DISK_TERMS_UNSET=1
run_drainer_fg kreal
check "(k-real) a harness seed needs 2,064 MB — the live arm's pair, not the 8,144 pre-start worst case" \
  'grep -q "need=2064MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(k-real) …and 12,000 MB free above a 500 MB floor is 5 lanes of that size" \
  'grep -q "disk=5 " "$LAST_AI/logs/ai-drainer.log" && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 5 ]' \
  "$(grep -E 'START:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k0) THE TARGET LINE'S FIELD ORDER IS INTACT — the 4-field `read` would fold the disk fields ──
# `read -r a b c d <<<"1 2 3 4 5"` puts "4 5" in `d`. `mem_pool` is what carries that risk, and
# NOTHING asserted it before, so a fifth field could have landed as `pool=1488 5 12000 3000MB`.
check "(k0) mem_pool is still ONE number (a trailing field would have been folded into it)" \
  'grep -Eq "pool=[0-9]+MB@75%/512MB[)]" "$LAST_AI/logs/ai-drainer.log" && grep -q "disk=5 free=12000MB need=2064MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k1) THE DISK CEILING BINDS, AND IT IS THE MINIMUM OF THREE ───────────────────────────────
# 16 cores → cpu 40; 16,000 MB → mem 22; (12,000−500)/3,000 → disk 3. Disk wins: target=3.
RUN_NCPU=16 RUN_MEM=16000 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500
RUN_DISK_FREE_MB=12000 RUN_DISK_LANE_NEED_MB=3000
run_drainer_fg k1
check "(k1) the disk binds below cpu and memory → target 3, and all three terms are printed" \
  'grep -q "target=3 (cpu=40 mem=22" "$LAST_AI/logs/ai-drainer.log" && grep -q "disk=3 free=12000MB need=3000MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(k1) …and exactly 3 lanes are dispatched, no more" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 3 ]' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── (k2) ⛔ THE INCIDENT: 1.7 GB FREE, 2,064 MB PER LANE → NOTHING DISPATCHED, EXIT 0 ──────
# Before this change the same reading produced `target=22 … dispatching 7`, one spawn-gate refusal,
# and a RED unit. A full volume is a fact about the box, so the tick must end GREEN and NAME it.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500
RUN_DISK_FREE_MB=1721 RUN_DISK_LANE_NEED_MB=2064
run_drainer_fg k2
check "(k2) 1,721 MB free at 2,064 MB per lane → target 0, nothing dispatched" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "disk=0 free=1721MB need=2064MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1) dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(k2) …and the tick is a NAMED skip, EXIT 0 — not a failed unit" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "SKIP: nothing to add" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC"

reset_run
# ── (k3) THE FLOOR IS SUBTRACTED — 1,499 free is 0 lanes, 1,500 free is 1 ────────────────────
# need=1000, floor=500. Dropping the subtraction gives floor(1499/1000)=1 — one lane on a box that
# has NOT kept its reserve. This is why the boundary is 1499 and not 2564 (both readings agree there).
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500
RUN_DISK_FREE_MB=1499 RUN_DISK_LANE_NEED_MB=1000
run_drainer_fg k3a
check "(k3) 1,499 MB free with a 500 MB floor → 0 lanes (the reserve is not spent on a lane)" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "disk=0 free=1499MB need=1000MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
RUN_DISK_FREE_MB=1500
run_drainer_fg k3b
check "(k3) one more megabyte (1,500) → exactly 1 lane" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 1 ] && grep -q "disk=1 free=1500MB" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:' "$LAST_AI/logs/ai-drainer.log" | head -1) dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── (k4) AN UNREADABLE READING FAILS CLOSED, BY NAME — the required direction here ─────────────
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500
RUN_DISK_FREE_MB=unreadable RUN_DISK_LANE_NEED_MB=2064
run_drainer_fg k4
check "(k4) an unreadable free-disk seam FAILS the tick naming the seam, dispatching nothing" \
  '[ "$LAST_RC" -eq 1 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "DISK_FREE_MB=.unreadable. is not a whole number of MB — a STATED seam" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep 'FAIL:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k4b) ⛔ AN UNAVAILABLE MODULE DEGRADES — IT DOES NOT TAKE THE BOX TO ZERO ─────────────────────
# This arm was written the other way round (expecting a fail-closed tick) and the SUITE corrected it:
# four of its own non-vacuity arms run a MUTANT COPY of the drainer from a temp dir, where no
# `spawn-gate.sh` sits beside it — a fail-closed probe made those runs dispatch ZERO lanes and exit 1
# before reaching the code under test. That is the field shape too (a runtime dir seeded without the
# module), and an INERT drainer is worse than a disk term that is absent: the box would dispatch
# nothing, for ever, quietly. So an unavailable predicate keeps the pre-#2159 behaviour and says so.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_SPAWN_GATE_MOD="$ROOT/no-such-spawn-gate.sh"
run_drainer_fg k4b
check "(k4b) an unavailable module still DISPATCHES (cores+memory) — the box is not left inert" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ] && grep -q "disk=off" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(k4b) …and the degradation is NAMED with its remedy, not silent" \
  'grep -q "the disk term is DISABLED for this tick" "$LAST_AI/logs/ai-drainer.log" && grep -q "SPAWN_GATE_MOD=.* is not a readable file" "$LAST_AI/logs/ai-drainer.log" && grep -q "SPAWN_GATE_MOD states it outright" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep 'NOTE:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(k4b) …and it does NOT read as the deliberate need=0 (the two reasons are distinguishable)" \
  '! grep -q "DISK_LANE_NEED_MB=0 — an explicit" "$LAST_AI/logs/ai-drainer.log"'

reset_run
# ── (k4e) NO MODULE ANYWHERE: the reason names the TWO paths it searched (the field shape the suite's
# own non-vacuity arms depend on). Those arms run a copy of the drainer out of `$ROOT`, where `$SELF_DIR`
# is `$ROOT` — so this arm runs a COPY too, which is the only way to reach that branch from here.
cp "$DRAINER" "$ROOT/drainer-copy-k4e.sh"
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_NO_SPAWN_GATE_MOD=1
run_drainer_fg k4e "$ROOT/drainer-copy-k4e.sh"
check "(k4e) with no module beside it, a COPY still dispatches and names BOTH searched paths" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ] && grep -qF "looked at $ROOT/o-k4e/spawn-gate.sh and $ROOT/spawn-gate.sh" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep 'NOTE:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k4c) A STATED SEAM IS VALIDATED BEFORE THE DEGRADE DECISION (order, measured) ────────────
# With `DISK_FREE_MB=unreadable` AND an unreachable module, the first build took the degrade branch
# and silently DISCARDED the garbage seam — the tick dispatched on cores+memory instead of refusing a
# value an operator typed wrong. A stated-but-unreadable seam is a fault in the READING, so it fails
# closed even when the improvement is also absent.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_FREE_MB=unreadable
RUN_SPAWN_GATE_MOD="$ROOT/no-such-spawn-gate.sh"
run_drainer_fg k4c
check "(k4c) a garbage seam FAILS even when the module is also unreachable (the seam is not discarded)" \
  '[ "$LAST_RC" -eq 1 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "is not a whole number of MB — a STATED seam that cannot be read" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep 'FAIL:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k4d) AN OUT-OF-RANGE SEAM IS REFUSED, NOT WRAPPED INTO A NEGATIVE ──────────────────────────
# MEASURED: `9223372036854775808` converts to a NEGATIVE, then `disk_free − DISK_MIN_FREE_MB` wraps
# back to a large POSITIVE, so `[ "$headroom" -ge 0 ]` cannot catch it and the disk term silently never
# binds (the line even printed `free=-9223372036854775808MB`). The cap is the module's own `is_limit`
# rule (<=9 digits), not an invention of this file.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_FREE_MB=9223372036854775808
run_drainer_fg k4d
check "(k4d) a 19-digit seam is REFUSED by name (it would wrap and disable the term silently)" \
  '[ "$LAST_RC" -eq 1 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "is 19 digits; this seam is capped at 9" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep 'FAIL:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k4f) THE FLOOR SEAM'S WIDTH IS TESTED ON THE RAW STRING, BEFORE `10#` ────────────────────────
# ⛔ MEASURED (review round 2): `DISK_MIN_FREE_MB=18446744073909551616` is 20 digits and `10#` WRAPS it
# to `200000000`, which PASSES both the `>= 1` and `<= 249999999` bounds. So a range check applied after
# the conversion cannot see the wrap: the floor became 200,000,000 MB, the ceiling floored to 0, and the
# tick logged `disk=0 free=4000MB need=1000MB disk_floor=200000000MB` at rc 0 with **no WARN at all** —
# an inert drainer presented as a measured box fact. The width rule must run on the string, like
# `spawn-gate.sh:203`'s `is_limit`.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=18446744073909551616
RUN_DISK_FREE_MB=4000 RUN_DISK_LANE_NEED_MB=1000
run_drainer_fg k4f
check "(k4f) a 20-digit floor is caught on the RAW string and falls back to 500 — not wrapped in-band" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "WARN: DISK_MIN_FREE_MB=.*is 20 digits" "$LAST_AI/logs/ai-drainer.log" && grep -q "disk_floor=500MB" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "disk_floor=200000000MB" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep -E 'WARN: DISK_MIN_FREE_MB' "$LAST_AI/logs/ai-drainer.log" | head -1) $(grep 'START:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(k4f) …and the term still BINDS (3 lanes fit in 4000-500 over 1000) — the wrap would have made it 0" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "disk=[3-9]" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep 'START:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k4g) A MODULE THAT ANSWERS A NON-NUMBER IS *NOT* THE FAIL-CLOSED ARM — IT IS UNKNOWN ───────
# Round 2 proved the removed arms could never fire: `_disk_probe` digit-validates its own reading, so a
# module answering `abc` hands back nothing and is indistinguishable from UNKNOWN. The behaviour is
# therefore DEGRADE (rc 0, named NOTE, `disk=off`), and this arm pins it so the two shapes cannot
# silently swap back into a claim the code does not implement.
mkdir -p "$ROOT/o-k4g"
printf '%s\n' \
  'disk_free_mb() { printf "abc"; }' \
  'disk_lane_costs() { printf "1"; }' \
  'disk_lane_need() { printf "1000"; }' \
  > "$ROOT/o-k4g/spawn-gate.sh"
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500 RUN_SPAWN_GATE_MOD="$ROOT/o-k4g/spawn-gate.sh"
run_drainer_fg k4g
check "(k4g) a module answering a non-number DEGRADES (rc 0, named NOTE, disk=off) — not a silent FAIL arm" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "NOTE: the disk term is DISABLED" "$LAST_AI/logs/ai-drainer.log" && grep -q "disk=off" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep -E 'NOTE: the disk term' "$LAST_AI/logs/ai-drainer.log" | head -1)"
# ⛔ AND IT MUST PROVE THE MODULE WAS *CONSULTED* (round 3). The three clauses above are satisfied
# VERBATIM by a run in which NO module was found at all, so on their own they cannot tell "sourced and
# answered abc" from "never looked for" — the exact defect round 2 raised against (k4e) and fixed
# there. The probe's own reason is the distinguishing text, and it names the file.
check "(k4g) …and it PROVES the stub was sourced (not merely absent) — the reason names the file and says it did not answer" \
  'grep -qF "$ROOT/o-k4g/spawn-gate.sh is present and was sourced but did not answer the disk question" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep -E 'NOTE: the disk term' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k4h) THE FLOOR AGREES WITH `spawn-gate.sh` ON THE ZERO SHAPE, NOT ONLY ON THE WIDTH ─────────
# ⛔ MEASURED (review round 3): `spawn-gate.sh`'s `is_num` rejects every `0*` form, so the gate resolves
# `DISK_MIN_FREE_MB=007` to **500 MB** — while the drainer's hand-copied rule accepted it as **7 MB**.
# The planner would floor on 7 MB and plan lanes the gate then refuses at rc 77: two answers to "is this
# volume full" for one volume, which is the class #3395 removed. Both halves are pinned below.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=007
RUN_DISK_FREE_MB=4000 RUN_DISK_LANE_NEED_MB=1000
run_drainer_fg k4h
check "(k4h) a leading-zero floor resolves to 500 — the answer spawn-gate.sh gives, not 7" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "WARN: DISK_MIN_FREE_MB=.*has a leading zero" "$LAST_AI/logs/ai-drainer.log" && grep -q "disk_floor=500MB" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "disk_floor=7MB" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep -E 'WARN: DISK_MIN_FREE_MB' "$LAST_AI/logs/ai-drainer.log" | head -1)"
# ⛔ AND THE GATE'S ANSWER IS RESOLVED BY EXECUTION, NOT BY GREPPING ITS SOURCE (review round 4).
# The round-3 version asserted one link of a three-link chain (`is_num` rejects `0*`) and would stay
# green if `spawn-gate.sh:203` stopped routing the floor through `is_limit` — a live risk, because that
# same file already chose a `case` validator over `is_num` for disk readability, on purpose. Sourcing
# the module in a subshell makes the arm fail on a SEMANTIC divergence instead of on a reformat.
GATE_FLOOR_007=$(DISK_MIN_FREE_MB=007 bash -c '. "$1" >/dev/null 2>&1; printf %s "$DISK_MIN_FREE_MB"' _ "$HERE/spawn-gate.sh" 2>/dev/null)
check "(k4h) …and the GATE resolves that same 007 to 500 — the SAME floor, resolved by the gate itself" \
  '[ "$GATE_FLOOR_007" = "500" ]' \
  "gate resolved 007 -> '$GATE_FLOOR_007' (want 500)"

reset_run
# ── (k5) AN EXPLICIT `need = 0` DISABLES THE TERM, SAYS SO, AND DOES NOT CRASH ─────────────────
# `$(( x / 0 ))` KILLS the shell — so a divisor taken before this branch would abort the tick mid-lock
# with no FAIL: and no STOP: line at all. The assertion is that the tick SURVIVES and dispatches.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500
RUN_DISK_FREE_MB=10 RUN_DISK_LANE_NEED_MB=0
run_drainer_fg k5
check "(k5) need=0 does not crash the tick (a bare division would have) and lanes are dispatched" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -ge 1 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(k5) …and the disabled term is STATED on the line, not silently absent" \
  'grep -q "disk=off (DISK_LANE_NEED_MB=0 — an explicit per-lane requirement of 0 MB)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k5b) A `need` the MODULE derived as 0 is a DIFFERENT FACT from a seam that said 0 ────────
# The two reasons must not be conflated: one is an operator's deliberate choice, the other is a
# module summing zero cost terms. The first build named `DISK_LANE_NEED_MB=0` in BOTH cases — the same
# wrong-diagnosis class `k4` caught for the module path.
RUN_NCPU=4 RUN_MEM=8192 RUN_TARGET=
run_drainer_fg k5b
check "(k5b) a module-derived need=0 says so, and does NOT claim an operator set DISK_LANE_NEED_MB=0" \
  'grep -q "disk=off (the predicate answered need=0 MB" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "DISK_LANE_NEED_MB=0 — an explicit" "$LAST_AI/logs/ai-drainer.log" && [ "$LAST_RC" -eq 0 ]' \
  "rc=$LAST_RC $(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (k6) ⛔ THE TARGET IS STALE BY LANE 2, SO THE LOOP ASKS AGAIN ──────────────────────────────
# A counter stub models the only thing that makes the re-ask necessary: a disk that FALLS as this tick
# creates its own worktrees. Reads in order 10000, 6000, 4000, 0 → the tick plans 5, fits 2, stops.
# With the in-loop check removed, a tick planned at 10,000 MB would dispatch all 5 onto a dead volume.
printf '%s\n' \
  'disk_free_mb() { local f="$DISK_COUNTER_FILE" n; n="$(cat "$f" 2>/dev/null || printf 0)"; n=$((n + 1)); printf "%s" "$n" >"$f"; case "$n" in 1) printf 10000 ;; 2) printf 6000 ;; 3) printf 4000 ;; *) printf 0 ;; esac; }' \
  'disk_lane_costs() { printf "0 0 1000\n"; }' \
  'disk_lane_need() { local t="${1:-0}" s="${2:-0}" r="${3:-0}" w; if [ "$t" -gt "$s" ]; then w="$t"; else w="$s"; fi; printf "%s\n" "$(( w + r ))"; }' \
  >"$ROOT/disk-counter-gate.sh"
# exported, not just assigned: `run_drainer_fg` runs the drainer as a CHILD through `env`, so a bare
# shell variable would never reach the stub's `$DISK_COUNTER_FILE` and the counter would restart every
# read — a stub bug that reads exactly like the defect the arm is looking for.
export DISK_COUNTER_FILE="$ROOT/disk-counter-k6"
RUN_NCPU=2 RUN_MEM=8192 RUN_TARGET= RUN_DISK_MIN_FREE_MB=500 \
  RUN_SPAWN_GATE_MOD="$ROOT/disk-counter-gate.sh"
run_drainer_fg k6
unset DISK_COUNTER_FILE
check "(k6) the tick plans 5 from the first reading, then STOPS at the disk floor after 2" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ] && grep -q "STOP: disk floor — dispatched 2 of 5 lane(s)" "$LAST_AI/logs/ai-drainer.log"' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep -E 'STOP:|START:' "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(k6) …and that stop is a NAMED box fact, EXIT 0, not a failed unit" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "NOT a tick failure" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC"

reset_run
# ── (k8) A PIN OVERRIDES THE DERIVED CEILING — BUT NEVER THE HARD GUARD (both halves) ──────────
# Half 1: pin 6 against a disk ceiling of 3 → the PIN wins (the same structure the swap/load guards
# already have: those are hard guards, cpu/mem/disk are derived ceilings).
RUN_NCPU=16 RUN_MEM=16000 RUN_TARGET=6 RUN_DISK_MIN_FREE_MB=500
RUN_DISK_FREE_MB=4000 RUN_DISK_LANE_NEED_MB=1000
run_drainer_fg k8a
check "(k8) a PINNED target is not clamped by the disk ceiling (it is a derived ceiling)" \
  'grep -q "target=6 (PINNED by TARGET_LANES)" "$LAST_AI/logs/ai-drainer.log" && grep -q "disk=3 " "$LAST_AI/logs/ai-drainer.log" && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 6 ]' \
  "$(grep -E 'START:|SKIP:' "$LAST_AI/logs/ai-drainer.log" | head -1) dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
# Half 2: the same pin on a box under the floor → the in-loop hard guard still refuses to create a
# single worktree. A pin is an operator's call about the TARGET, never about the volume.
RUN_DISK_FREE_MB=600
run_drainer_fg k8b
check "(k8) …but the in-loop HARD GUARD cannot be pinned past — 0 worktrees created" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "STOP: disk floor — dispatched 0 of 6 lane(s)" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep -E 'STOP:|START:' "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── ARM (f): THE CENSUS COUNTS THE LAUNCHER'S WORKERS TOO (durable terminals have no pidfile) ──
# The evidence census must come from the LAUNCHER (`wt_count`), not `pgrep` and not `tmux ls`: a
# durable-terminal worker's tree hangs off the daemon, so no pidfile here names it and no process
# pattern finds it. `worker-terminal.sh` is stubbed with a controlled count, which is the only way to
# assert the union deterministically.
STUB="$ROOT/stubwt"; mkdir -p "$STUB"
# The clamp's PROBE is pinned from here on, for every arm that asserts a launcher count: an arm that
# let the real `ps` answer would count the operator's own fleet (39 lane-shaped processes on this Mac)
# and would assert different things on a Mac than on a quiet cell.
fake_ps "$ROOT/ps-9" 9
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\nlane-2\talive\n'; }
wt_count() { local n=0 p; for p in "$@"; do n=$((n + 2)); done; printf '%s\n' "${WT_CENSUS_N:-2}"; }
WT_EOF
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-9" RUN_TARGET=3
run_drainer_fg f
check "(f) 2 launcher workers + target 3 → 1 dispatched, and the START line attributes the count" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 1 ] && grep -q "alive=2 (dispatcher=0 launcher=2)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"
# A STALE module (verbs present, embedded python empty) must not read as "no workers" — that is the
# measured macOS bash-3.2 mis-parse, and on this path it silently over-dispatches.
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY=""; WT_WS_PY=""
wt_table() { printf ''; }
wt_count() { printf '0\n'; }
WT_EOF
run_drainer_fg f2
check "(f) a STALE worker-terminal.sh is NAMED, and the census degrades to the dispatcher's" \
  'grep -q "launcher census unavailable: .*stale" "$LAST_AI/logs/ai-drainer.log" && grep -q "alive=0 (dispatcher=0" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── ARM (s): THE LAUNCHER CENSUS IS A BOUND, NOT A COUNT (agent-infra#3882) ────────────────
# ⛔ THE MEASURED DEFECT. On pi-cell-3 (2026-11-10) a tick printed
# `SKIP: nothing to add — alive=36 (dispatcher=2 launcher=34)` while the SAME box held **9** live `pi`
# processes, 25 GB RAM free and 0 OOM kills. `wt_count` counts cmux `terminals[].running` — "a shell is
# running in that terminal", i.e. UI liveness — so a `wt-*` terminal whose `pi` has exited counts as a
# live lane for ever, `target − alive ≈ 0`, and the tick stands down with exit 0 and a message that
# looks healthy. The clamp is `min(wt_count, live lane processes)` and it is LOUD when it fires.
# The numbers below are the issue's own fixture values, not invented ones.
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\nlane-2\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
fake_ps "$ROOT/ps-9" 9
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-9" RUN_TARGET=10
run_drainer_fg s
check "(s) 34 terminal rows + 9 lane processes → the census is CLAMPED to 9" \
  'grep -q "alive=9 (dispatcher=0 launcher=9)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(s) …and it DISPATCHES into the capacity the phantom terminals were hiding" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(s) …and the drift is LOUD, on its OWN line (the issue's indicator 3)" \
  'grep -q "census-mismatch launcher=34 pi=9 clamped=9 disp=0" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -c "census-mismatch" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) mismatch line(s)"
# ⛔ THE "SEPARATE FROM alive=" ASSERTION THAT LIVED HERE IS DELETED (#3886 review, P2-2), not reworded:
# `! grep -q "alive=[0-9]* .*census-mismatch"` PASSED on the PRE-FIX code and no mutation of this diff
# could redden it — `log_line` writes its own timestamped line and the `alive=` builder is unchanged, so
# the two can never merge. The positive assertion directly above is the whole claim (if the line is
# missing, it fails), so the dead one only told the next reader indicator 3 was covered twice.

reset_run
# ── (s2) A CENSUS THAT IS RIGHT SAYS NOTHING (no noise on the healthy path) ────────────────────
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '9\n'; }
WT_EOF
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-9" RUN_TARGET=9
run_drainer_fg s2
check "(s2) 9 terminal rows vs 9 lane processes → counted as 9, and NO mismatch line" \
  'grep -q "alive=9 (dispatcher=0 launcher=9)" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "census-mismatch" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=|census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -2 | tr '\n' ' ')"

reset_run
# ── (s3) ⛔ THE MOST IMPORTANT ARM: AN UNREADABLE PROCESS COUNT NEVER CLAMPS ──────────────────
# This file's own polarity (`_census_dispatcher`: "AN UNREADABLE COMMAND LINE IS ALIVE") is that
# UNKNOWN IS ALIVE, and the census is now the only thing bounding the lane total. So a `ps` that cannot
# answer must leave `wt_count` intact: clamping to 0 here would read "the box is empty" from a reading
# that never happened — the OVER-DISPATCH direction, which is the expensive one. BOTH failure shapes are
# asserted, because a `ps` that prints NOTHING and exits 0 is the one that looks like success.
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
fake_ps "$ROOT/ps-empty" empty
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-empty" RUN_TARGET=10
run_drainer_fg s3
check "(s3) a ps that SUCCEEDS with no output → the census stays 34 (NOT clamped to 0)" \
  'grep -q "alive=34 (dispatcher=0 launcher=34)" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "census-mismatch" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=|census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(s3) …and with 34 counted against target 10 the tick dispatches NOTHING, exit 0" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && [ "$LAST_RC" -eq 0 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
fake_ps "$ROOT/ps-fail" fail
RUN_PS="$ROOT/ps-fail"
run_drainer_fg s3b
check "(s3) a ps that FAILS → the census still stays 34" \
  'grep -q "alive=34 (dispatcher=0 launcher=34)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (s4) A GENUINELY IDLE BOX CLAMPS TO ZERO — the direction the fix exists for ──────────────
# If the clamp could not reach 0 it would be inert for the measured case one notch further (every
# terminal phantom, no lane alive at all), so 0 must be reachable. The fake `ps` population also holds
# the `case`-pattern mention line described above, which is why the expected reading is `pi=0` and not
# `pi=1`: a substring predicate counts it (measured on the operator's Mac 2026-11-11: 43 matches, 4 of
# them this shape, the same self-match lane.sh:88 records for `pgrep -f`), and this arm is what would go
# red if this predicate ever drifted back to substring matching.
fake_ps "$ROOT/ps-0" 0
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-0" RUN_TARGET=2
run_drainer_fg s4
check "(s4) 34 rows + zero lane processes → clamped to 0, and the box dispatches again" \
  'grep -q "alive=0 (dispatcher=0 launcher=0)" "$LAST_AI/logs/ai-drainer.log" && grep -q "census-mismatch launcher=34 pi=0 clamped=0" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=|census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -2 | tr '\n' ' ')"
check "(s4) …and a shell whose argv only NAMES a lane script is NOT counted as one" \
  'grep -q "pi=0 " "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (s5) ⛔ THE TOKEN SPLIT MUST NOT PATHNAME-EXPAND (#3882 review, P3) ───────────────────────
# The split in `_is_lane_process` is UNQUOTED, so `for t in $c` GLOBS as well as splits. A process whose
# argv holds a wildcard (`bash -c 'rm -f *.log'`) had that token expanded against the drainer's CWD — and
# on the launchd path that CWD is `$O`, which holds `lane.sh` / `fix-one.sh`. So a wildcard could MATCH a
# lane script and inflate `procs`, holding the clamp inert exactly when someone is diagnosing the box.
# MEASURED before the `set -f` fix — with lane.sh + fix-one.sh + pi in the CWD:
#   _is_lane_process "bash -c echo *"   → COUNTED (the `*` expanded to lane.sh)
# This arm is what goes red if the globbing ever returns: the population is ONE command line whose only
# lane-ish text is a wildcard, from a CWD that holds three lane-shaped filenames, and the reading must
# be pi=0.
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
mkdir -p "$ROOT/globby"
: >"$ROOT/globby/lane.sh"; : >"$ROOT/globby/fix-one.sh"; : >"$ROOT/globby/pi"
cat >"$ROOT/ps-glob" <<'PSG_EOF'
#!/usr/bin/env bash
case "$*" in *"-p "*) exec ps "$@" ;; esac
printf '%s\n' "1000 1 /bin/bash -c echo *"
PSG_EOF
chmod +x "$ROOT/ps-glob"
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-glob" RUN_CWD="$ROOT/globby" RUN_TARGET=2
run_drainer_fg s5
check "(s5) a WILDCARD in an argv is not expanded into a lane (CWD holds lane.sh, fix-one.sh, pi)" \
  'grep -q "census-mismatch launcher=34 pi=0 clamped=0" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=|census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -2 | tr '\n' ' ')"

reset_run
# ── (s6) ⛔ THE DISPATCHER CENSUS IS GLOB-FREE TOO (#3886 review round 3) ───────────────────
# `(s5)` covers `_is_lane_process` only: its `ps` stub feeds `_live_lane_processes` (the LAUNCHER
# clamp). `_counts_as_lane` — the DISPATCHER census — had the identical unguarded split, and MEASURED
# a mutation of exactly that guard left the whole suite green:
#   M1: `_counts_as_lane` guard+restore deleted → 109 passed, 0 failed  (invisible)
#   M2: `_is_lane_process` guard+restore deleted → 108 passed, 1 failed  ((s5), the control)
# This class had already shipped twice (#3882 → #3886) for want of an arm, so here is the arm: ONE live
# dispatcher pidfile whose `ps -p` answer is a wildcard, run from a CWD holding lane-shaped filenames.
# With the guard the census reads 0; without it the `*` expands to the file named `pi` and it reads 1.
o="$ROOT/o-s6"; ai="$ROOT/ai-s6"; mkdir -p "$o/bg" "$ai"
plant_lane s6 1 >/dev/null
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '0\n'; }
WT_EOF
cat >"$ROOT/ps-disp" <<'PSD_EOF'
#!/usr/bin/env bash
case "$*" in
  *"-p "*) printf '%s\n' "/bin/bash -c echo *" ;;   # the argv the dispatcher census will test
  *)       : ;;                                      # `-A`: no lane-shaped processes for the clamp
esac
PSD_EOF
chmod +x "$ROOT/ps-disp"
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-disp" RUN_CWD="$ROOT/globby" RUN_TARGET=2
run_drainer_fg s6
check "(s6) the DISPATCHER census does not expand a wildcard into a lane either" \
  'grep -q "alive=0 (dispatcher=0 launcher=0)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (s7) ⛔ THE TWO POPULATIONS COMPOSED: NO LANE IS COUNTED TWICE (#3886 review, P2-1) ─────────
# Every arm above runs with `dispatcher=0` (no live pidfile), and the only one WITH a live pidfile —
# `(s6)` — has `wt_count=0`. So the shipped arithmetic `alive = disp_alive + min(wt_count, procs)` was
# never exercised with both terms non-zero, and it counted each live dispatcher lane TWICE: once in
# `disp_alive`, and again in `procs` (the SAME `bash …/nonblocking-dispatch.sh` subshell). The safe
# direction is over-count, but over-count STANDS THE TICK DOWN — on a cell (MAX_LANES = 2.5 × 4 = 10)
# `disp_alive=2` + `procs=9` ⇒ `alive=11 > 10` with a slot free, which is the exact failure #3882 exists
# to end, one term smaller. `census-mismatch` could not reveal it: its `pi=` was truthful, the SUM was not.
# Here: 1 live dispatcher lane, 34 terminal rows, 3 lane-shaped processes (the planted lane's own argv +
# 2 real launcher lanes). Disjoint arithmetic ⇒ launcher = min(34, 3 − 1) = 2, alive = 1 + 2 = 3 ⇒ one
# of a 4-target dispatched. The pre-fix code reads alive = 1 + min(34, 3) = 4 ⇒ dispatched 0: the mutant
# of this fix reddens exactly these rows.
o="$ROOT/o-s7"; ai="$ROOT/ai-s7"; mkdir -p "$o/bg" "$ai"
plant_lane s7 1 >/dev/null
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
# `-p` delegates to the REAL ps (the planted lane is a real process, and the dispatcher census reads its
# argv); `-A` is the injected population, and it CONTAINS that lane's argv — which is the whole point.
cat >"$ROOT/ps-composed" <<PSC_EOF
#!/usr/bin/env bash
case "\$*" in *"-p "*) exec ps "\$@" ;; esac
printf '%s\n' "1000 1 bash $ROOT/nonblocking-dispatch.sh 60 0 /dev/null"
printf '%s\n' "1001 1 /usr/local/bin/pi -p --provider deepseek --model deepseek-flash brief-0"
printf '%s\n' "1002 1 /usr/local/bin/pi -p --provider deepseek --model deepseek-flash brief-1"
PSC_EOF
chmod +x "$ROOT/ps-composed"
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-composed" RUN_TARGET=4
run_drainer_fg s7
check "(s7) a live dispatcher lane is NOT counted twice: alive=3, not 4" \
  'grep -q "alive=3 (dispatcher=1 launcher=2)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(s7) …so the tick DISPATCHES into the slot the double count was hiding" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "(s7) …and the mismatch line carries the overlap, so pi= is not read as the launcher's share" \
  'grep -q "census-mismatch launcher=34 pi=3 clamped=2 disp=1" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (s7b) ONE PROCESS NAMED BY TWO PIDFILES IS ONE LANE ────────────────────────────────────────
# The overlap in `(s7)` is SUBTRACTED from the launcher's process count, so a process counted twice
# under the dispatcher's name would remove two processes `procs` held once — an under-read of the
# launcher's share, i.e. the over-dispatch direction. `(s7)` cannot see that (its overlap is 1 either
# way and the totals coincidentally agree), so here is the arm that can: the SAME pid in two pidfiles,
# `wt_count=0` so `alive` IS the dispatcher count. Deduped ⇒ 1. Without the dedupe ⇒ 2.
o="$ROOT/o-s7b"; ai="$ROOT/ai-s7b"; mkdir -p "$o/bg" "$ai"
# ⛔ `plant_lane` OUTSIDE a `$(…)` here. Called inside one, its backgrounded lane inherits the command
# substitution's pipe and does not survive it — MEASURED: the pidfile was written but the pid was already
# gone by the time the drainer censused (dispatcher=0, and the arm failed for a reason unrelated to itself).
plant_lane s7b 1 >/dev/null
p7="$(cat "$o/bg/seed-lane-1.pid")"
printf '%s' "$p7" >"$o/bg/seed-lane-2.pid"
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '0\n'; }
WT_EOF
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-composed" RUN_TARGET=2
run_drainer_fg s7b
check "(s7b) two pidfiles naming ONE pid count as ONE dispatcher lane" \
  'grep -q "alive=1 (dispatcher=1 launcher=0)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1)"

reset_run
# ── (s9) ⛔ THE OVERLAP USES THE PREDICATE THAT COUNTED THE LANE (round 5, P2) ────────────────
# The overlap is the INTERSECTION of "in `disp_alive`" and "inside `procs`", so it must be measured with
# `_counts_as_lane` — the narrower rule that actually added the lane to `n`. Measured with the broader
# `_is_lane_process`, a pidfile lane whose argv only THAT rule accepts (`./pi -p x`: `_counts_as_lane`=N
# because it only takes a bare `pi` or an absolute-path basename; `_is_lane_process`=Y) was SUBTRACTED
# from `procs` and added to nothing — one live lane in NEITHER half, so `alive` read one lane too low and
# the tick dispatched into a full box. Broad is the safe direction for a BOUND, never for a SUBTRACTION.
o="$ROOT/o-s9"; ai="$ROOT/ai-s9"; mkdir -p "$o/bg" "$ai"
# a real process whose argv[0] is `./pi` (so `_counts_as_lane` rejects it and `_is_lane_process` takes it)
/bin/bash -c 'exec -a ./pi sleep 60' &
p9=$!
echo "$p9" >>"$ROOT/pids"
printf '%s' "$p9" >"$o/bg/seed-lane-1.pid"
rows_s9="$ROOT/rows-s9"
{ printf '%s 1 ./pi -p x\n' "$p9"
  printf '200 1 /usr/local/bin/pi -p --provider deepseek brief-0\n'
  printf '201 1 /usr/local/bin/pi -p --provider deepseek brief-1\n'; } >"$rows_s9"
cat >"$ROOT/ps-s9" <<PSS_EOF
#!/usr/bin/env bash
case "\$*" in *"-p "*) exec ps "\$@" ;; esac
cat "$rows_s9" 2>/dev/null || exit 0
PSS_EOF
chmod +x "$ROOT/ps-s9"
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-s9" RUN_TARGET=10
run_drainer_fg s9
check "(s9) a lane the dispatcher half REJECTS stays in the launcher's share — alive=3, not 2" \
  'grep -q "alive=3 (dispatcher=0 launcher=3)" "$ai/logs/ai-drainer.log"' \
  "$(grep -E "START:|SKIP:" "$ai/logs/ai-drainer.log" | head -1)"
check "(s9) …and it is NOT subtracted from procs, so no lane vanishes from both halves" \
  'grep -q "census-mismatch launcher=34 pi=3 clamped=3 disp=0" "$ai/logs/ai-drainer.log"' \
  "$(grep "census-mismatch" "$ai/logs/ai-drainer.log" | head -1)"

reset_run
# ── (s8b) ⛔ "ps PRODUCED OUTPUT" IS NOT "ps ANSWERED" (#3886 review round 4) ────────────────
# The root rule reads `ps -A -o pid=,ppid=,command=` and requires pid-prefixed rows, so a `ps` that
# prints its USAGE TEXT to stdout and exits 0 is UNREADABLE, not "a table with no lane in it" — the
# difference between `wt_count` standing and the census clamping to 0, i.e. the over-dispatch direction.
# `(s8)` covers the parent test and nothing covered this guard: deleting it left the suite green
# (MEASURED), which is why the doc and the code disagreed about this exact shape until now.
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
cat >"$ROOT/ps-usage" <<'PSU_EOF'
#!/usr/bin/env bash
case "$*" in *"-p "*) exec ps "$@" ;; esac
printf 'ps: illegal option -- A\nusage: ps [-AaCcEefhjlMmrSTvwXx]\n'
exit 0
PSU_EOF
chmod +x "$ROOT/ps-usage"
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-usage" RUN_TARGET=10
run_drainer_fg s8b
check "(s8b) a ps printing USAGE TEXT and exiting 0 is UNREADABLE — the census stays 34, not 0" \
  'grep -q "alive=34 (dispatcher=0 launcher=34)" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "census-mismatch" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E "alive=|census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(s8b) …so a phantom-full box dispatches NOTHING rather than clamping on a reading that never happened" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && [ "$LAST_RC" -eq 0 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── (s8) ⛔ A LANE IS NOT A PROCESS (#3886 review round 4, P2) ────────────────────────────────
# Every lane this box runs contributes more than one lane-shaped process: the `bash …/lane.sh` wrapper
# AND the `pi` it execs. Counting processes therefore read ~2× the lane count, so
# `share = procs − overlap` landed at ~2× the launcher's lanes — and an over-count STANDS THE TICK DOWN,
# which is precisely the argument (s7) was fixed with, at twice the size. MEASURED on a 9-lane table in
# that shape at target 10: `alive=18`, `SKIP: nothing to add`, one slot free — #3882's own symptom, with
# a `census-mismatch` line reporting `pi=18` truthfully while the reading was wrong.
# Here: 9 lanes, each as TWO lane-shaped rows (wrapper + its `pi` child, child's ppid = wrapper pid),
# 34 terminal rows, target 10. Roots ⇒ procs=9 ⇒ launcher=9 ⇒ one slot, and the tick dispatches it.
fake_ps "$ROOT/ps-pair" 9 pair
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf 'lane-1\talive\n'; }
wt_count() { printf '34\n'; }
WT_EOF
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_PS="$ROOT/ps-pair" RUN_TARGET=10
run_drainer_fg s8
check "(s8) 9 lanes × 2 lane-shaped processes each → the census counts 9 LANES, not 18 processes" \
  'grep -q "census-mismatch launcher=34 pi=9 clamped=9 disp=0" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep "census-mismatch" "$LAST_AI/logs/ai-drainer.log" | head -1)"
check "(s8) …so the tick DISPATCHES into the slot the doubled count was hiding" \
  'grep -q "alive=9 (dispatcher=0 launcher=9)" "$LAST_AI/logs/ai-drainer.log" && [ "$(dispatched  "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' \
  "$(grep "START:" "$LAST_AI/logs/ai-drainer.log" | head -1) dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── ARM (g): THE VERDICT — a lane's own exit status, settled by the NEXT tick ────────────────
FAKE_LANE_SECS=0 FAKE_RC=0 RUN_TARGET=1
run_drainer_fg g
sleep 0.5
run_drainer_fg g                       # same state dir: settles the lane the first tick started
check "(g) a lane that finished rc=0 is reported DONE, and the settling tick exits 0" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "DONE: lane ai-drain-.* finished rc=0" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC · $(grep -E "DONE|FAIL" "$LAST_AI/logs/ai-drainer.log" | tail -1)"
check "(g) …and its worktree was removed once its pid was gone" \
  '[ "$(ls -d "$LAST_AI"/wt-drainer-ai-drain-* 2>/dev/null | grep -vc "\.lane-pid$")" -eq 0 ]' \
  "$(ls -d "$LAST_AI"/wt-drainer-ai-drain* 2>/dev/null | wc -l | tr -d " ")"
FAKE_RC=3
run_drainer_fg g
sleep 0.5
run_drainer_fg g
check "(g) a lane that REFUSED (rc=3) makes the settling tick FAIL and names it" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "exited 3" "$LAST_AI/logs/ai-drainer.log"' "rc=$LAST_RC"
check "(g) a settled record is reported EXACTLY ONCE (the record is deleted)" \
  '[ "$(grep -c "exited 3" "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' \
  "mentions=$(grep -c "exited 3" "$LAST_AI/logs/ai-drainer.log")"
FAKE_RC=0 FAKE_NO_PIDFILE=1
run_drainer_fg g
check "(g) a dispatcher that returns with NO pidfile makes the tick FAIL" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "missing or unreadable" "$LAST_AI/logs/ai-drainer.log"' "rc=$LAST_RC"
FAKE_NO_PIDFILE=0

reset_run
# ── ARM (h): a dispatcher with no status file is a WARN, not a fabricated verdict ───────────
# The older overlay `bg-dispatch.sh` — this script's FIRST preference, and the dispatcher in use on the
# box tonight — writes `<name>.pid` and `<name>.log` and no `.rc` at all. Demanding one turned every
# healthy lane into FAIL: a permanent false red on the one health screen.
NORC="$ROOT/dispatch-norc.sh"
cat >"$NORC" <<'NORC_EOF'
#!/usr/bin/env bash
set -u
NAME="$1"; O="${O:?}"; D="$O/bg"; mkdir -p "$D"
( sleep 0 ) &
echo "$!" > "$D/$NAME.pid"
exit 0
NORC_EOF
chmod +x "$NORC"
o="$ROOT/o-h"; ai="$ROOT/ai-h"; mkdir -p "$o/bg" "$ai"
_dr_h() { O="$o" AI="$ai" DISPATCH="$NORC" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
  WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=1 LANE_TIMEOUT=60 SLICE_WIDTH=10 \
  SLICE_TOTAL=70 RC_GRACE_S=1 bash "$DRAINER" >/dev/null 2>&1; echo $?; }
rc="$(_dr_h)"; sleep 0.5; rc2="$(_dr_h)"
check "(h) a dispatcher with no status file: the settling tick exits 0 and NAMES the gap" \
  '[ "$rc2" -eq 0 ] && grep -q "records no exit status" "$ai/logs/ai-drainer.log"' "rc=$rc rc2=$rc2"
check "(h) …and it does not claim DONE for it" '! grep -q "DONE: lane" "$ai/logs/ai-drainer.log"'

reset_run
# ── ARM (i): the leftover reaper must not eat a LIVE lane's checkout, and must not guess ────
# The measured defect it replaces: a worktree's name carried the TICK's pid, which is dead the moment
# the tick exits, so the next tick removed a live lane's checkout with its uncommitted work.
o="$ROOT/o-i"; ai="$ROOT/ai-i"; mkdir -p "$o/bg" "$ai/state" "$ai/wt-drainer-ai-drain-999999-1-1"
bash "$ROOT/nonblocking-dispatch.sh" 60 0 /dev/null & live_p=$!
echo "$live_p" >>"$ROOT/pids"
printf '%s' "$live_p" >"$ai/wt-drainer-ai-drain-999999-1-1.lane-pid"
mkdir -p "$ai/wt-drainer-ai-drain-999999-2-1"                 # UNKNOWN: no sidecar at all
RUN_TARGET=1 run_drainer_fg i
check "(i) a LIVE lane's leftover worktree is left alone" \
  '[ -d "$ai/wt-drainer-ai-drain-999999-1-1" ]' "tree gone"
check "(i) a tree with NO sidecar is UNKNOWN and left for an operator" \
  '[ -d "$ai/wt-drainer-ai-drain-999999-2-1" ]' "tree gone"
kill "$live_p" 2>/dev/null; wait "$live_p" 2>/dev/null; sleep 0.5   # reap it: `kill -0` is TRUE for a zombie
RUN_TARGET=1 run_drainer_fg i
check "(i) once its lane is gone the leftover IS reclaimed (the reaper is not inert either)" \
  '[ ! -d "$ai/wt-drainer-ai-drain-999999-1-1" ]' "tree still present"

reset_run
# ── ARM (i2): A DEAD PIDFILE IS NOT A DEAD LANE (agent-infra#2787) ─────────────────────────────
# THE MEASURED DEFECT. A tick removed a lane's checkout TWO MINUTES after launching it into a
# `cap=3000s` lane; the worker kept running with `getcwd: cannot access parent directories` and lost
# whatever it had not committed. The only proof of "this lane has ended" was `kill -0 <recorded pid>`,
# and the recorded pid is whatever process the DISPATCHER chose to name — in the incident the launcher
# was gone while the worker it started was alive and mid-task. Arm (i) cannot see this: its lane pid is
# ALIVE, so the old pid test alone already refused it. This arm plants the real shape — a WORKER holding
# the checkout whose pid is nowhere in this drainer's records, and a recorded pid that is already dead.
#
# Three surfaces mis-read that one lane, and all three are graded: the REAP (destroys the work), the
# CENSUS (`lanes=0` while a lane ran — the incident's own log line) and the SLICE WINDOW (a second lane
# free to take the same PRs).
_i2_plant() { # <tag> → sets I2_O I2_AI I2_NAME I2_WT and starts I2_HOLD (the holder)
  I2_O="$ROOT/o-$1"; I2_AI="$ROOT/ai-$1"
  mkdir -p "$I2_O/bg" "$I2_AI/state/lanes"
  I2_NAME="ai-drain-010234-999002-1"
  I2_WT="$I2_AI/wt-drainer-$I2_NAME"
  git -C "$SEED" worktree add -f "$I2_WT" "$SEED_REF" >/dev/null 2>&1
  # the WORKER: its cwd is the checkout (its argv names nothing — that is the real `pi -p … <brief>` shape)
  ( cd "$I2_WT" && exec sleep 300 ) &
  I2_HOLD=$!
  echo "$I2_HOLD" >>"$ROOT/pids"
  sleep 0.3
  # the recorded pid is DEAD — the launcher died, the worker did not
  ( exit 0 ) & local p=$!; wait "$p" 2>/dev/null
  printf '%s' "$p" > "$I2_WT.lane-pid"
  printf '%s' "$p" > "$I2_AI/state/lanes/$I2_NAME.pid"
  printf '10' > "$I2_AI/state/lanes/$I2_NAME.slice"
  printf '0' > "$I2_O/bg/$I2_NAME.rc"
}
_i2_run() { # <tag> <drainer> [extra env...] → sets LAST_RC; TARGET 1 so the tick tops up nothing and the
  #             line it prints is the census itself
  local tag="$1" script="$2"; shift 2
  env O="$ROOT/o-$tag" AI="$ROOT/ai-$tag" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
    NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
    DRAINER_OS=Linux WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=1 LANE_TIMEOUT=60 \
    SLICE_WIDTH=10 SLICE_TOTAL=70 RC_GRACE_S=1 "$@" bash "$script" >/dev/null 2>&1
  LAST_RC=$?
  LAST_AI="$ROOT/ai-$tag"
}
_i2_plant i2
# ⛔ THE HELD RECORD CARRIES A NON-ZERO STATUS FOR THIS FIRST TICK, so the row that says "the tick does
# not report a FAILED lane for a lane that is still running" can actually FAIL (review finding, PR
# #3918). With the plant's default `rc=0` a mis-settle logs `DONE:` and exits 0 — so that row stayed
# GREEN with the holder gate deleted, asserting a behaviour it could not observe. A non-zero status
# makes the pre-fix behaviour loud: the settle reports `FAIL: lane …` and the tick exits 1. The zero-rc
# fixture is restored below, because the "settles DONE exactly once" leg asserts the clean-status path.
printf '3' >"$I2_O/bg/$I2_NAME.rc"
_i2_run i2 "$DRAINER"
check "(i2) ★ the #2787 shape: a LIVE worker under a DEAD recorded pid keeps its checkout" \
  '[ -d "$I2_WT" ]' "the checkout was removed under a live worker — this is the P0 the arm exists for"
check "(i2) …and the lane is NOT settled: its record stands, so its verdict is reported when it truly ends" \
  '[ -f "$I2_AI/state/lanes/$I2_NAME.pid" ]' "record deleted for a lane that is still working"
check "(i2) …and the refusal NAMES the holder, so an operator can see who is holding it" \
  'grep -q "KEEP: not removing $I2_WT .*pid $I2_HOLD) still holds it" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'KEEP|REAPED' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
check "(i2) …and the CENSUS counts it — alive=1 with the instrument named (the incident read lanes=0)" \
  'grep -q "alive=1" "$LAST_AI/logs/ai-drainer.log" && grep -q "held=1(pid-gone-checkout-held)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'SKIP:|START:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
check "(i2) …and its SLICE WINDOW stays held (6 of 7 free, so a second lane cannot take its PRs)" \
  'grep -q "free_windows=6/7" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -o 'free_windows=[0-9]*/[0-9]*' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
check "(i2) …and the tick does not report a FAILED lane for a lane that is still running" \
  '! grep -q "FAIL: lane $I2_NAME" "$LAST_AI/logs/ai-drainer.log" && [ "$LAST_RC" -eq 0 ]' \
  "rc=$LAST_RC $(grep -E 'FAIL' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
check "(i2) …and the kept tree is probed ONCE per tick, so the log does not read as two refusals" \
  '[ "$(grep -c "KEEP: not removing $I2_WT" "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' \
  "keep-lines=$(grep -c "KEEP: not removing $I2_WT" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(i2) …and it is NOT counted as a REAPED leftover (nothing was reaped)" \
  '! grep -q "REAPED:" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'REAPED' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
# …and the reaper is NOT INERT: once the holder is gone the same record settles, exactly once, and the
# checkout is reclaimed. A gate that keeps every tree for ever passes every assertion above.
kill "$I2_HOLD" 2>/dev/null; wait "$I2_HOLD" 2>/dev/null; sleep 0.4
printf '0' >"$I2_O/bg/$I2_NAME.rc"          # the lane's real status, now that it is allowed to end
_i2_run i2 "$DRAINER"
check "(i2) once the holder exits, the SAME record settles as DONE (exactly once)" \
  '[ ! -f "$I2_AI/state/lanes/$I2_NAME.pid" ] && [ "$(grep -c "DONE: lane $I2_NAME" "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' \
  "records=$(ls "$I2_AI/state/lanes" 2>/dev/null | tr '\n' ' ') mentions=$(grep -c "DONE: lane $I2_NAME" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(i2) …and its checkout is reclaimed (the gate is not a permanent keep)" \
  '[ ! -d "$I2_WT" ]' "tree still present after the holder exited"

reset_run
# ── ARM (i3): THE PROBE IS FAIL-CLOSED — an unproven removal does not happen ─────────────────
# Both witnesses unavailable is the state a box with no `/proc` AND a stale/missing `wt-lifecycle.sh` is
# in (version skew is real: `$O` is seeded file by file). Nothing can then be proven about the tree, and
# an unproven removal is the one thing this pass may not do — so it keeps the tree and NAMES the gap.
reset_run
_i2_plant i3
_i2_run i3 "$DRAINER" WTL="$ROOT/no-such-wt-lifecycle.sh" PROC_ROOT="$ROOT/no-such-proc"
check "(i3) ⛔ an UNEVALUABLE holder probe keeps the tree (fail closed, never a silent removal)" \
  '[ -d "$I2_WT" ]' "the tree was removed on a probe that could not be evaluated"
check "(i3) …and says which witness is missing, by name" \
  'grep -q "the live-holder probe could not be evaluated" "$LAST_AI/logs/ai-drainer.log" && grep -q "wt-lifecycle.sh" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'KEEP' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
# the holder exits, and the SAME record is reclaimed once the probe can be evaluated again — the gate
# is fail-closed, not a latch.
kill "$I2_HOLD" 2>/dev/null; wait "$I2_HOLD" 2>/dev/null; sleep 0.4
_i2_run i3 "$DRAINER"          # SAME state dir: this is the same record, retried
check "(i3) …and it is not a permanent block: with the probe available again it is reclaimed" \
  '[ ! -d "$I2_WT" ]' "tree still present"
# ⛔ AND THE MODULE IS NOT THE ONLY PROOF (the version-skew direction): a STALE wt-lifecycle.sh must not
# keep every tree for ever on a Linux box, because the /proc witness answers the same question without it.
reset_run
_i2_plant i3c
I3C_PROC=""
if [ ! -d /proc ]; then
  # macOS lacks /proc; synthesize PROC_ROOT (with a 1/cwd baseline entry so removing $I2_HOLD yields rc=1, not rc=2).
  I3C_PROC="$ROOT/fake-proc-i3c"
  mkdir -p "$I3C_PROC/1" "$I3C_PROC/$I2_HOLD"
  ln -sfn / "$I3C_PROC/1/cwd"
  ln -sfn "$(cd "$I2_WT" && pwd -P)" "$I3C_PROC/$I2_HOLD/cwd"
fi
if [ -n "$I3C_PROC" ]; then
  _i2_run i3c "$DRAINER" WTL="$ROOT/no-such-wt-lifecycle.sh" PROC_ROOT="$I3C_PROC"
else
  _i2_run i3c "$DRAINER" WTL="$ROOT/no-such-wt-lifecycle.sh"
fi
check "(i3) a stale/missing wt-lifecycle.sh does NOT disarm the gate — the /proc witness still sees the holder" \
  '[ -d "$I2_WT" ] && grep -q "cwd-inside-the-worktree" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'KEEP' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
# ⛔ …AND IT IS STILL FAIL-CLOSED, NOT "ONE WITNESS ANSWERED SO THE OTHER MAY BE DROPPED" (review finding,
# PR #3918). With the module stale AND the holder gone, /proc answers "none" — and that must NOT be read
# as proof of absence, because the ARGV witness is unevaluable and a `pytest <wt>/…` holder has a cwd
# elsewhere. The old code let witness B's "none" overwrite witness A's "I could not tell" and deleted the
# tree; the docs and the header both promised it would not.
kill "$I2_HOLD" 2>/dev/null; wait "$I2_HOLD" 2>/dev/null; sleep 0.4
if [ -n "$I3C_PROC" ]; then
  rm -rf "$I3C_PROC/$I2_HOLD"
  _i2_run i3c "$DRAINER" WTL="$ROOT/no-such-wt-lifecycle.sh" PROC_ROOT="$I3C_PROC"
else
  _i2_run i3c "$DRAINER" WTL="$ROOT/no-such-wt-lifecycle.sh"
fi
check "(i3) ⛔ witness B's 'none' does NOT override witness A being unevaluable — the tree is KEPT" \
  '[ -d "$I2_WT" ]' "a stale module silently dropped the argv witness and the tree was removed"
check "(i3) …and the KEEP line names the stale module, with its remedy" \
  'grep -q "live-holder probe could not be evaluated" "$LAST_AI/logs/ai-drainer.log" && grep -q "deploy-harness.sh" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'KEEP' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
_i2_run i3c "$DRAINER"          # unpinned: the module beside the script answers again
check "(i3) …and with the module available again the SAME record is reclaimed" \
  '[ ! -d "$I2_WT" ]' "tree still present"

reset_run
# ── ARM (i3b): THE ARGV WITNESS IS EXERCISED ON ITS OWN (witness A, no /proc) ─────────────────
# Witness B's cwd match cannot see a holder whose cwd is ELSEWHERE and whose argv names the checkout
# (`pytest <wt>/tests`, `rsync src <wt>`, a `bash -c "cd <wt> && …"` client). Only `wt_live_holders`' argv
# witness can, and every other arm lets /proc answer first — so a mutation of the `wt_live_holders` leg
# left the whole suite green (review finding, PR #3918). Here `/proc` is unavailable and the holder is
# argv-only, so the ARGV witness is the only thing that can keep the tree.
reset_run
I3_O="$ROOT/o-i3b"; I3_AI="$ROOT/ai-i3b"
mkdir -p "$I3_O/bg" "$I3_AI/state/lanes"
I3_NAME="ai-drain-010234-999004-1"
I3_WT="$I3_AI/wt-drainer-$I3_NAME"
git -C "$SEED" worktree add -f "$I3_WT" "$SEED_REF" >/dev/null 2>&1
I3_WT_CANON="$(cd "$I3_WT" && pwd -P)"
# the holder: cwd is the SUITE's dir, not the tree; its argv names the canonical tree path.
# Single-process python3 avoids macOS /bin/sh tail-exec optimization and prevents orphan sleep children on SIGTERM (#4803).
( cd "$ROOT" && exec python3 -c 'import time; time.sleep(300)' "$I3_WT_CANON/brief.md" ) &
I3_HOLD=$!
echo "$I3_HOLD" >>"$ROOT/pids"
sleep 0.3
( exit 0 ) & p=$!; wait "$p" 2>/dev/null
printf '%s' "$p" > "$I3_WT.lane-pid"
printf '%s' "$p" > "$I3_AI/state/lanes/$I3_NAME.pid"
printf '20' > "$I3_AI/state/lanes/$I3_NAME.slice"
printf '0' > "$I3_O/bg/$I3_NAME.rc"
I2_O="$I3_O"; I2_AI="$I3_AI"; I2_NAME="$I3_NAME"; I2_WT="$I3_WT"; I2_HOLD="$I3_HOLD"
_i2_run i3b "$DRAINER" PROC_ROOT="$ROOT/no-such-proc"
check "(i3b) ⛔ the ARGV witness alone keeps the tree (a holder whose cwd is elsewhere)" \
  '[ -d "$I2_WT" ] && grep -q "argv-lists-the-worktree" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'KEEP' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
kill "$I2_HOLD" 2>/dev/null; wait "$I2_HOLD" 2>/dev/null; sleep 0.4
_i2_run i3b "$DRAINER" PROC_ROOT="$ROOT/no-such-proc"
check "(i3b) …and it is reclaimed once the argv-only holder is gone" \
  '[ ! -d "$I2_WT" ]' "tree still present"

reset_run
# ── ARM (i4): THE SEED IS A TICK PRECONDITION, PROVEN BEFORE THE FIRST LANE (#2787) ────────────
# The incident's tick both destroyed a live checkout AND could not rebuild one, because `SEED_REPO`
# (`/tmp/cell-ai-main`) was simply gone. A per-lane `FAIL: cannot create a worktree` reached after
# briefs, sidecars and records leaves the tick's state ambiguous — so a missing seed dispatches NOTHING
# and writes NOTHING, and says what is missing.
reset_run
RUN_TARGET=1 RUN_SEED_REPO="$ROOT/no-such-seed"
run_drainer_fg i4
check "(i4) a MISSING seed refuses the tick, by name" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "FAIL: SEED_REPO=.*is not a git checkout" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep -E 'FAIL' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
check "(i4) …BEFORE any lane: no brief, no worktree, no record, no dispatch" \
  '[ "$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null | wc -l | tr -d " ")" -eq 0 ] && [ "$(ls "$LAST_AI/state/lanes" 2>/dev/null | wc -l | tr -d " ")" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && [ ! -e "$LAST_AI/state/drainer-brief.md" ] && [ -z "$(ls "$LAST_AI"/state/drainer-brief-* 2>/dev/null)" ]' \
  "trees=$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null | wc -l | tr -d " ") briefs=$(ls "$LAST_AI"/state/drainer-brief* 2>/dev/null | wc -l | tr -d " ") records=$(ls "$LAST_AI/state/lanes" 2>/dev/null | wc -l | tr -d " ") dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
reset_run
RUN_TARGET=1 RUN_SEED_REF="origin/no-such-ref"
run_drainer_fg i4b
check "(i4) …and a seed that cannot reach SEED_REF refuses too, naming the ref and the remedy" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "has no ref '\''origin/no-such-ref'\''" "$LAST_AI/logs/ai-drainer.log" && grep -q "git -C .* fetch origin" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC $(grep -E 'FAIL' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"

reset_run
# ── ARM (i5): "THE TREE COULD NOT BE DELETED" IS NOT "THE LANE IS STILL RUNNING" (#3918 review) ⛔
# `_rm_wt` returns 1 on the WARN path (both removal routes refused). Treating ANY non-zero as "held"
# made such a lane un-settleable for ever: never reported, counted as live, its window held. The lane
# HAS ended — the tree is just not reclaimable yet — so it must settle exactly as before and keep the
# WARN. Reproduced by making the checkout undeletable (mode 0555, so neither `git worktree remove` nor
# `rm -rf` can empty it). Skipped only for root, which ignores the mode bit.
if [ "$(id -u)" = "0" ]; then
  echo "skip (i5) — running as root, an undeletable-by-mode checkout cannot be staged"
else
  reset_run
  _i2_plant i5
  kill "$I2_HOLD" 2>/dev/null; wait "$I2_HOLD" 2>/dev/null; sleep 0.3   # the lane is GONE; only the tree stands
  chmod 0555 "$I2_WT" 2>/dev/null
  _i2_run i5 "$DRAINER"
  check "(i5) ⛔ a tree that cannot be deleted still SETTLES (the lane ended — the tree is just stuck)" \
    '[ ! -f "$I2_AI/state/lanes/$I2_NAME.pid" ] && grep -q "DONE: lane $I2_NAME" "$LAST_AI/logs/ai-drainer.log"' \
    "record=$([ -f "$I2_AI/state/lanes/$I2_NAME.pid" ] && echo present || echo settled) $(grep -E 'DONE|WARN: could not remove' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
  check "(i5) …the refusal is still NAMED (the WARN is kept, not swallowed)" \
    'grep -q "WARN: could not remove the worktree" "$LAST_AI/logs/ai-drainer.log"' \
    "$(grep -E 'WARN: could not remove' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
  # ⛔ …AND NAMED ONCE. The settle probes it, and `_reap_leftovers` runs later in the SAME tick; a second
  # probe logged the identical WARN twice, which reads like two different failures (review note, PR
  # #3918). One probe per tree per tick — a later tick retries, as the WARN says.
  check "(i5) …and it is probed ONCE per tick (the same WARN is not logged twice)" \
    '[ "$(grep -c "WARN: could not remove the worktree" "$LAST_AI/logs/ai-drainer.log")" -eq 1 ]' \
    "warn-lines=$(grep -c "WARN: could not remove the worktree" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
  check "(i5) …and it is NOT counted as a live lane (it never appears as held)" \
    '! grep -q "held=1(pid-gone-checkout-held)" "$LAST_AI/logs/ai-drainer.log"' \
    "$(grep -E 'SKIP:|START:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
  chmod 0755 "$I2_WT" 2>/dev/null; rm -rf "$I2_WT" 2>/dev/null
fi

# ── NON-VACUITY (HOLDER GATE): delete BOTH witness families and arm (i2) MUST fail ──────────
# The mutation is the DEFECT ITSELF — "a dead pidfile is a dead lane" — restored by deleting the gate
# between the shipped markers. If (i2) still passed here, its kept checkout would be proving nothing
# about the gate: every removal would already be safe for some other reason.
# ⛔ BOTH FAMILIES, BECAUSE THIS TREE HAS TWO REASONS TO SURVIVE (merge note, #2800 × #3918). Before the
# two holder gates were fused, deleting this one was the WHOLE revert: `_rm_wt` was the only place a
# holder was looked for. It is not any more — `_wt_holder` (the #2800 cwd witness) is a second, and it
# keeps the tree on its own — so a mutant that removes only the first now proves nothing about either
# and the two rows below would be asserting a behaviour they cannot observe. The mutant therefore
# deletes the #2787 gate AND neuters the #2800 witness, which restores exactly the pre-#2800 behaviour
# ("the recorded pid is dead, so the checkout is mine to delete").
reset_run
MUTG="$ROOT/ai-drainer-nogholder.sh"
awk '/──8<── holder-gate/{inblk=1} !inblk{print} /──8<── \/holder-gate/{inblk=0}' "$DRAINER" >"$MUTG"
awk '/──8<── holder-gate/{inblk=1} !inblk{print} /──8<── \/holder-gate/{inblk=0}' "$DRAINER" \
  | awk 'index($0, "_wt_holder \"$canon\"; rc=$?") > 0 { print "  rc=1"; next } { print }' >"$MUTG"
check "mutation: BOTH holder witness families were removed from the copy (and _rm_wt survived it)" \
  '[ -s "$MUTG" ] && ! grep -q "holder=\"\$(_drain_holder" "$MUTG" && ! grep -q "^  _wt_holder \"\$canon\"" "$MUTG" && grep -q "^_rm_wt() {" "$MUTG"' \
  "gated=$(grep -c 'holder="\$(_drain_holder' "$MUTG" 2>/dev/null) wt_holder=$(grep -c '^  _wt_holder "\$canon"' "$MUTG" 2>/dev/null) rmwt=$(grep -c '^_rm_wt() {' "$MUTG" 2>/dev/null)"
_i2_plant mv
# ⛔ THE MUTANT RUN CARRIES THE SAME NON-ZERO STATUS ARM (i2) PLANTS, so this block PROVES the row above
# can redden: with the gate deleted the record settles, the tick reports `FAIL: lane …` and exits 1 —
# exactly what "…does not report a FAILED lane for a lane that is still running" asserts is absent
# (review finding, PR #3918). Without this pair the row was green under every revert of the diff.
printf '3' >"$I2_O/bg/$I2_NAME.rc"
_i2_run mv "$MUTG"
check "non-vacuity: without the holder gate the live worker's checkout IS removed (so (i2) can fail)" \
  '[ ! -d "$I2_WT" ]' "tree survived — the gate is not what makes (i2) pass"
check "non-vacuity: …and the mis-settle IS reported as a FAILED lane (so the (i2) no-FAIL row can fail)" \
  'grep -q "FAIL: lane $I2_NAME" "$LAST_AI/logs/ai-drainer.log" && [ "$LAST_RC" -ne 0 ]' \
  "rc=$LAST_RC $(grep -E 'FAIL: lane|DONE: lane' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
kill "$I2_HOLD" 2>/dev/null; wait "$I2_HOLD" 2>/dev/null
# ── ARM (t): "PROVABLY DEAD" IS A QUESTION ABOUT THE LANE, NOT ABOUT ONE PID (agent-infra#2800) ──
# ⛔ THE DEFECT THIS ARM EXISTS FOR. `$O/bg/<name>.pid` is the dispatcher's BACKGROUNDED SUBSHELL and
# `pi` is that subshell's CHILD (both shipped dispatchers record `$!` of `( … run_agent … ) &`), so
# `kill -0 <pid>` answers "is the subshell gone" — not "is the lane gone". When the subshell dies ALONE
# (the OOM killer picking the larger-RSS member of the pair, an operator signalling the recorded pid, a
# parent shell exiting under a dispatcher that does not `exec`) the agent survives, reparented away from
# the pid the record names, and the tick's `git worktree remove --force` deleted the checkout it was
# still writing in. The fixture IS that shape, and it is REAL processes — a subshell that forks a child
# whose CWD is the checkout and is then SIGKILLed, leaving the child alive:
#
#     ( cd <wt> && { sleep 60 & echo $! >child.pid; wait; } ) &   # the "subshell" the pidfile names
#     kill -9 <that subshell>                                     # → the child survives, reparented
#
# The child's `ppid` is 1 by then, so a parent-chain walk cannot find it; its CWD is the checkout, which
# is the witness the gate actually uses.
o="$ROOT/o-t"; ai="$ROOT/ai-t"; mkdir -p "$o/bg" "$ai/state" "$ai/state/lanes"
wt_t="$ai/wt-drainer-ai-drain-888888-1-1"
git -C "$SEED" worktree add -f "$wt_t" "$SEED_REF" >/dev/null 2>&1
( cd "$wt_t" && { sleep 60 & printf '%s' "$!" >"$ROOT/t-child.pid"; wait; } ) &
lane_t=$!
echo "$lane_t" >>"$ROOT/pids"
printf '%s' "$lane_t" >"$ai/state/lanes/ai-drain-888888-1-1.pid"
printf '%s' "$lane_t" >"$wt_t.lane-pid"
printf '0\n' >"$o/bg/ai-drain-888888-1-1.rc"      # the lane's outcome IS recorded (settle reports it)
if wait_for_path "$ROOT/t-child.pid" 25; then
  child_t="$(cat "$ROOT/t-child.pid" 2>/dev/null)"
  kill -9 "$lane_t" 2>/dev/null                 # ⛔ SIGKILL: the subshell gets no chance to clean up
  sleep 0.4
  RUN_TARGET=0 run_drainer_fg t               # target 0: the settle/reap pass is the whole subject
  check "(t1) a lane pid that is DEAD while its child lives in the checkout does NOT remove it" \
    '[ -d "$wt_t" ]' "checkout gone — a live agent's tree was deleted"
  check "(t1) …the child is alive and reparented (the fixture is the real shape, not a stubbed tree)" \
    'kill -0 "$child_t" 2>/dev/null && [ "$(ps -o ppid= -p "$child_t" 2>/dev/null | tr -d " ")" != "$lane_t" ]' \
    "child=$child_t ppid=$(ps -o ppid= -p "$child_t" 2>/dev/null | tr -d ' ')"
  held_t="$(grep -m1 'HELD:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
  check "(t1) …the tick NAMES the holder and the reading that refused (pid $child_t, cwd witness)" \
    "grep -qF 'LIVE process still holds it (pid $child_t has this checkout as its cwd)' <<<\"\$held_t\"" \
    "held='${held_t:-<none>}'"
  check "(t1) …and the lane is NOT settled while its checkout is held — the record STANDS, so its verdict is reported ONCE, when it truly ends" \
    '[ -f "$ai/state/lanes/ai-drain-888888-1-1.pid" ] && ! grep -q "DONE: lane ai-drain-888888-1-1" "$LAST_AI/logs/ai-drainer.log"' \
    "record=$( [ -f "$ai/state/lanes/ai-drain-888888-1-1.pid" ] && echo present || echo settled ) verdict-lines=$(grep -c 'DONE: lane ai-drain-888888-1-1' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
  check "(t1) …and the hold is DURABLE, not re-logged every tick (one HELD transition + one aggregate)" \
    '[ "$(grep -c "HELD:" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)" -eq 2 ] && [ -f "$wt_t.lane-held" ]' \
    "HELD lines=$(grep -c 'HELD:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) marker=$( [ -f "$wt_t.lane-held" ] && echo yes || echo no )"
  # ⛔ AND IT IS A TRANSITION, NOT A PER-TICK WARN (a WARN per tree per tick is how a reader learns to
  # ignore the log — the same ruling this file's LEAVE line already records). A SECOND tick over the
  # SAME held tree adds only the aggregate count: one per-tree line, in total, however long it stays.
  RUN_TARGET=0 run_drainer_fg t
  check "(t1) …a second tick adds only the COUNT (1 per-tree transition, 2 aggregates), never a re-WARN" \
    '[ "$(grep -c "HELD: lane .* NOT removed" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)" -eq 1 ] && [ "$(grep -c "HELD: 1 leftover worktree(s) are quarantined" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)" -eq 2 ]' \
    "transitions=$(grep -c 'HELD: lane .* NOT removed' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) aggregates=$(grep -c 'leftover worktree(s) are quarantined' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
  # ── (t2) NON-VACUITY: the gate must not be an inert KEEP-EVERYTHING (the #1095 accumulation) ────
  kill -9 "$child_t" 2>/dev/null                # the holder is gone; the checkout is still clean
  sleep 0.4
  RUN_TARGET=0 run_drainer_fg t
  check "(t2) …once the holder is gone the SAME checkout IS released (the gate is not keep-everything)" \
    '[ ! -d "$wt_t" ]' "checkout still present — the gate would accumulate for ever"
  check "(t2) …and the log says the hold is OVER, so a quarantined tree has a visible end" \
    'grep -q "RELEASED: .* the hold is over" "$LAST_AI/logs/ai-drainer.log"' \
    "$(grep -E 'RELEASED|HELD' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -2 | tr '\n' ' ')"
else
  bad "(t1) the subshell/child fixture never started (no $ROOT/t-child.pid) — the #2800 arms did not run"
fi

# ── (t3) A DEAD LANE THAT LEFT UNCOMMITTED WORK IS HELD, NOT DELETED ────────────────────────────
# The cwd witness can fail (no `/proc`, no `lsof`, a `hidepid` mount, a partial answer), so cleanliness
# is the SECOND safety property and it is the one that actually protects work that exists only on disk.
# A reaper that deletes a dirty checkout because a pid died is the report this issue is written from.
wt_d="$ai/wt-drainer-ai-drain-888888-2-1"
git -C "$SEED" worktree add -f "$wt_d" "$SEED_REF" >/dev/null 2>&1
printf 'only-copy\n' >"$wt_d/WORK.md"                  # untracked, uncommitted, the only copy
sleep 0 & dead_p=$!; wait "$dead_p" 2>/dev/null         # a pid that is PROVABLY gone
printf '%s' "$dead_p" >"$ai/state/lanes/ai-drain-888888-2-1.pid"
printf '%s' "$dead_p" >"$wt_d.lane-pid"
printf '0\n' >"$o/bg/ai-drain-888888-2-1.rc"
RUN_TARGET=0 run_drainer_fg t
check "(t3) a DIRTY checkout whose lane is gone is NOT removed" \
  '[ -d "$wt_d" ] && [ -f "$wt_d/WORK.md" ]' "the only copy of WORK.md was deleted"
check "(t3) …and the hold names the uncommitted work it refused to destroy" \
  'grep -q "UNCOMMITTED WORK (1 path(s), first: ?? WORK.md)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep 'HELD:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
# ── (t4) NON-VACUITY: once an operator clears the work, the same checkout is reclaimed ────────────
rm -f "$wt_d/WORK.md"
RUN_TARGET=0 run_drainer_fg t
check "(t4) …and once the work is cleared the same checkout IS reclaimed" \
  '[ ! -d "$wt_d" ]' "checkout still present — a dirty hold would never end"

# ── (t5) A MISSING CWD WITNESS IS NAMED, NEVER SILENT ───────────────────────────────────────────
# No `/proc` AND no `lsof` is a shape whole boxes live in, and refusing every removal there would keep
# every worktree for ever (#1095). So the removal proceeds on cleanliness alone — and says so, because
# "clean, so it went" must not read as "nothing was still running in it".
reset_run
wt_e="$ai/wt-drainer-ai-drain-888888-3-1"
git -C "$SEED" worktree add -f "$wt_e" "$SEED_REF" >/dev/null 2>&1
sleep 0 & dead_e=$!; wait "$dead_e" 2>/dev/null
printf '%s' "$dead_e" >"$ai/state/lanes/ai-drain-888888-3-1.pid"
printf '%s' "$dead_e" >"$wt_e.lane-pid"
printf '0\n' >"$o/bg/ai-drain-888888-3-1.rc"
RUN_TARGET=0 RUN_LO_MOD="$ROOT/no-such-live-ownership.sh" run_drainer_fg t
check "(t5) with no cwd witness a CLEAN checkout is still reclaimed (a degraded box does not freeze)" \
  '[ ! -d "$wt_e" ]' "checkout still present"
check "(t5) …and the tick NAMES the degradation instead of implying it checked everything" \
  'grep -q "DEGRADED: the cwd witness is UNAVAILABLE" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep 'DEGRADED:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"

# ── (t7) A CHECKOUT THAT CARRIES A `.git` IT CANNOT READ THROUGH IS HELD, NOT DELETED ─────────────
# ⛔ THE #2800 REVIEW'S P0, and the arm that would have caught it. The first cut asked git
# `rev-parse --git-dir` and treated a FAILURE as "not a git worktree, nothing to lose" — removable. But
# a lane checkout whose `$SEED_REPO` was re-cloned or moved, or whose `worktrees/<id>` admin entry was
# dropped (which this very file's `git worktree prune` can do), answers rc=128 to BOTH `rev-parse` and
# `status`: the work is on disk and only the METADATA is gone. That short-circuit `rm -rf`'d the only
# copy and logged "no uncommitted work". The fixture keeps the `.git` file and deletes what it points at.
reset_run
wt_g="$ai/wt-drainer-ai-drain-888888-4-1"
git -C "$SEED" worktree add -f "$wt_g" "$SEED_REF" >/dev/null 2>&1
printf 'only-copy\n' >"$wt_g/WORK.md"                 # the only copy — and git can no longer say so
gdir_g="$(sed -n 's/^gitdir: //p' "$wt_g/.git" 2>/dev/null)"
rm -rf "$gdir_g"                                       # the gitdir the checkout's .git file points at
sleep 0 & dead_g=$!; wait "$dead_g" 2>/dev/null
printf '%s' "$dead_g" >"$ai/state/lanes/ai-drain-888888-4-1.pid"
printf '%s' "$dead_g" >"$wt_g.lane-pid"
printf '0\n' >"$o/bg/ai-drain-888888-4-1.rc"
check "(t7) the fixture really is 'has a .git, cannot read through it' (not git's happy path)" \
  '[ -n "$gdir_g" ] && [ -e "$wt_g/.git" ] && ! git -C "$wt_g" rev-parse --git-dir >/dev/null 2>&1 && ! git -C "$wt_g" status --porcelain >/dev/null 2>&1' \
  "gdir='$gdir_g' rev-parse rc=$( git -C "$wt_g" rev-parse --git-dir >/dev/null 2>&1; echo $? )"
RUN_TARGET=0 run_drainer_fg t
check "(t7) a checkout whose gitdir is unreachable is NOT removed (lost metadata is not lost work)" \
  '[ -d "$wt_g" ] && [ -f "$wt_g/WORK.md" ]' "the only copy of WORK.md was deleted"
check "(t7) …and the hold says its state could not be READ, never that the tree was clean" \
  'grep -q "its state could not be read (git status rc=" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep 'HELD:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"

# ── (t7b) A CANNOT-VERIFY REFUSAL IS NOT "A LIVE HOLDER OR UNCOMMITTED WORK WAS MEASURED" ─────────
# ⛔ #2800 REVIEW ROUND 8, THE ONE P2 LEFT AT THIS HEAD. `_release_wt` returns 1 for three distinct
# refusals, and the tick folded all three into ONE aggregate counter whose single line says "a live
# holder or uncommitted work was measured". Two of those three are CANNOT-VERIFY: nothing was measured
# to hold the tree at all, only that the READING could not be taken. So on this path the operator-facing
# summary asserted a cause the tick had measured NOT to exist — verbatim the defect round 7 fixed for
# `STUCK:`, one bucket over — and the operator it misdirects goes hunting for a holder when the actual
# remedy is a re-seed / re-attach / mount.
# The fixture is arm (t7)'s unreadable-gitdir tree, reached by the REAP (no lane RECORD, only the tree's
# `.lane-pid` sidecar) because that is the pass that prints the aggregate; it gets its OWN state dir so
# the count cannot be contaminated by another arm.
# ⛔ THIS ROW MUST FAIL ON THE PRE-FIX CODE, and it does: with the third cause folded back into `h`, the
# folded sentence appears and `UNVERIFIABLE:` never does — both rows below redden. Demonstrated by
# reverting `_wt_cause_tally`'s cause branch and the `UNVERIFIABLE:` line in place.
reset_run
o_u="$ROOT/o-u"; ai_u="$ROOT/ai-u"; mkdir -p "$o_u/bg" "$ai_u/state/lanes"
wt_u="$ai_u/wt-drainer-ai-drain-888888-14-1"
git -C "$SEED" worktree add -f "$wt_u" "$SEED_REF" >/dev/null 2>&1
printf 'only-copy\n' >"$wt_u/WORK.md"                # real work, on disk, and git can no longer say so
gdir_u="$(sed -n 's/^gitdir: //p' "$wt_u/.git" 2>/dev/null)"
rm -rf "$gdir_u"                                       # the gitdir the checkout's .git file points at
sleep 0 & dead_u=$!; wait "$dead_u" 2>/dev/null          # a pid that is PROVABLY gone
printf '%s' "$dead_u" >"$wt_u.lane-pid"
RUN_TARGET=0 run_drainer_fg u
check "(t7b) the fixture's state cannot be READ — so nothing was measured to hold it" \
  '[ -d "$wt_u" ] && [ -f "$wt_u/WORK.md" ] && ! git -C "$wt_u" status --porcelain >/dev/null 2>&1' \
  "tree=$( [ -d "$wt_u" ] && echo present || echo gone ) status-rc=$( git -C "$wt_u" status --porcelain >/dev/null 2>&1; echo $? )"
check "(t7b) ⛔ a REFUSED READING is not summarised as 'a live holder or uncommitted work was measured'" \
  '! grep -q "a live holder or uncommitted work was measured" "$LAST_AI/logs/ai-drainer.log"' \
  "hold-cause lines=$(grep -c 'a live holder or uncommitted work was measured' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) — $(grep -E 'HELD:|UNVERIFIABLE:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -2 | tr '\n' ' ')"
check "(t7b) …and it is counted under its OWN outcome, which names no holder and no uncommitted work" \
  'grep -q "UNVERIFIABLE: 1 leftover worktree(s)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'UNVERIFIABLE:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
reset_run

# ── (t8) A STALE DEPLOYED WITNESS DOES NOT DISABLE THE CURRENT ONE (#2800 review round 2) ────────
# ⛔ `$O/live-ownership.sh` is the DEPLOYED copy and `$SELF_DIR`'s is the canonical one; a partial
# `deploy-harness.sh` re-seed leaves the deployed copy STALE (it predates `lo_cwd_rows`). Picking the
# first candidate that merely EXISTS made the cwd witness unavailable for the whole tick, so a live
# agent's checkout was released on CLEANLINESS ALONE. The fixture is (t1)'s real subshell/child shape
# plus a stale `$O` module: the holder MUST still be found, through `$SELF_DIR`. Its own tag (u) keeps
# its log separate — the other (t) arms run under tag `t` and (t5) deliberately logs DEGRADED there.
reset_run
o_u="$ROOT/o-u"; ai_u="$ROOT/ai-u"; mkdir -p "$o_u/bg" "$ai_u/state/lanes"
cat >"$o_u/live-ownership.sh" <<'EOS'
#!/usr/bin/env bash
# a STALE deployed copy: it predates lo_cwd_rows
lo_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
EOS
wt_h="$ai_u/wt-drainer-ai-drain-888888-5-1"
git -C "$SEED" worktree add -f "$wt_h" "$SEED_REF" >/dev/null 2>&1
( cd "$wt_h" && { sleep 60 & printf '%s' "$!" >"$ROOT/t8-child.pid"; wait; } ) &
lane_h=$!
echo "$lane_h" >>"$ROOT/pids"
printf '%s' "$lane_h" >"$ai_u/state/lanes/ai-drain-888888-5-1.pid"
printf '%s' "$lane_h" >"$wt_h.lane-pid"
printf '0\n' >"$o_u/bg/ai-drain-888888-5-1.rc"
if wait_for_path "$ROOT/t8-child.pid" 25; then
  child_h="$(cat "$ROOT/t8-child.pid" 2>/dev/null)"
  kill -9 "$lane_h" 2>/dev/null
  sleep 0.4
  RUN_TARGET=0 run_drainer_fg u
  check "(t8) a STALE deployed witness falls through to the current one — the live holder is still seen" \
    '[ -d "$wt_h" ]' "checkout gone — the stale \$O copy disabled the witness and cleanliness alone released a held tree"
  check "(t8) …and it did NOT report the box degraded (the witness it used was a working one)" \
    '! grep -q "DEGRADED: the cwd witness is UNAVAILABLE" "$LAST_AI/logs/ai-drainer.log"' \
    "$(grep 'DEGRADED:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
  kill -9 "$child_h" 2>/dev/null
  sleep 0.4
else
  bad "(t8) the subshell/child fixture never started (no $ROOT/t8-child.pid) — the stale-witness arm did not run"
fi

# ── (t9) A TABLE THAT DOES NOT PARSE IS UNREADABLE, NOT "NOBODY IS HERE" (#2800 review round 2) ──
# ⛔ The probe answering is NOT the same as its output being non-empty. A row-format drift made every
# checkout look unheld while the state said `ok` and NO `DEGRADED` note was ever written — "nobody is
# here" invented from "I could not read the table", the exact conflation `live-ownership.sh`'s
# capture-first arms exist to prevent. A module that defines the probe and prints rubbish is the fixture.
reset_run
o_v="$ROOT/o-v"; ai_v="$ROOT/ai-v"; mkdir -p "$o_v/bg" "$ai_v/state/lanes"
cat >"$o_v/live-ownership.sh" <<'EOS'
#!/usr/bin/env bash
# a witness whose TABLE does not parse: non-empty output, no <pid>\t<absolute-cwd> row
lo_cwd_rows() { printf 'garbage-no-separator\n'; }
EOS
wt_p="$ai_v/wt-drainer-ai-drain-888888-6-1"
git -C "$SEED" worktree add -f "$wt_p" "$SEED_REF" >/dev/null 2>&1
sleep 0 & dead_p=$!; wait "$dead_p" 2>/dev/null
printf '%s' "$dead_p" >"$ai_v/state/lanes/ai-drain-888888-6-1.pid"
printf '%s' "$dead_p" >"$wt_p.lane-pid"
printf '0\n' >"$o_v/bg/ai-drain-888888-6-1.rc"
RUN_TARGET=0 run_drainer_fg v
check "(t9) an unparseable process table is reported as a DEGRADED witness, never silently 'ok'" \
  'grep -q "DEGRADED: the cwd witness is UNAVAILABLE" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'DEGRADED:|REAPED:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -2 | tr '\n' ' ')"
check "(t9) …and the degraded box still reclaims the clean checkout (it does not freeze)" \
  '[ ! -d "$wt_p" ]' "checkout still present"

# ── (t10) ONE PROBE PER REMOVAL — AND NONE FOR A TREE THE CHEAP READING ALREADY HOLDS ─────────────
# Two behaviours, both introduced by round 2's P2s, pinned with a COUNTING probe stub (the suite's rule:
# a probe is INJECTED, never read off the host):
#   (a) two removals in ONE tick take TWO readings — the per-SITE memo this replaced took one, and the
#       declared residual is "the window is one probe wide";
#   (b) an already-quarantined DIRTY tree costs NONE on a later tick — otherwise the quarantine steady
#       state is a full process-table scan per held tree per tick, for ever, for zero removals.
reset_run
o_w="$ROOT/o-w"; ai_w="$ROOT/ai-w"; mkdir -p "$o_w/bg" "$ai_w/state/lanes"
cat >"$ROOT/count-probe.sh" <<EOS
#!/usr/bin/env bash
n="\$(cat '$ROOT/probe-count.txt' 2>/dev/null || printf 0)"
printf '%s\n' "\$((n + 1))" >'$ROOT/probe-count.txt'
exec ls -l "\$@"
EOS
chmod +x "$ROOT/count-probe.sh"
printf '0\n' >"$ROOT/probe-count.txt"
for k in 7 8; do
  wt_k="$ai_w/wt-drainer-ai-drain-888888-$k-1"
  git -C "$SEED" worktree add -f "$wt_k" "$SEED_REF" >/dev/null 2>&1
  sleep 0 & dk=$!; wait "$dk" 2>/dev/null
  printf '%s' "$dk" >"$ai_w/state/lanes/ai-drain-888888-$k-1.pid"
  printf '%s' "$dk" >"$wt_k.lane-pid"
  printf '0\n' >"$o_w/bg/ai-drain-888888-$k-1.rc"
done
RUN_TARGET=0 RUN_LO_CWD_PROBE="$ROOT/count-probe.sh" run_drainer_fg w
check "(t10) two removals in ONE tick take TWO cwd readings (the residual is one probe wide)" \
  '[ "$(cat "$ROOT/probe-count.txt" 2>/dev/null)" -eq 2 ] && [ ! -d "$ai_w/wt-drainer-ai-drain-888888-7-1" ] && [ ! -d "$ai_w/wt-drainer-ai-drain-888888-8-1" ]' \
  "probes=$(cat "$ROOT/probe-count.txt" 2>/dev/null) (want 2) · tree7=$( [ -d "$ai_w/wt-drainer-ai-drain-888888-7-1" ] && echo present || echo gone ) tree8=$( [ -d "$ai_w/wt-drainer-ai-drain-888888-8-1" ] && echo present || echo gone )"
wt_q="$ai_w/wt-drainer-ai-drain-888888-9-1"
git -C "$SEED" worktree add -f "$wt_q" "$SEED_REF" >/dev/null 2>&1
printf 'only-copy\n' >"$wt_q/WORK.md"
sleep 0 & dead_q=$!; wait "$dead_q" 2>/dev/null
printf '%s' "$dead_q" >"$ai_w/state/lanes/ai-drain-888888-9-1.pid"
printf '%s' "$dead_q" >"$wt_q.lane-pid"
printf '0\n' >"$o_w/bg/ai-drain-888888-9-1.rc"
RUN_TARGET=0 RUN_LO_CWD_PROBE="$ROOT/count-probe.sh" run_drainer_fg w
check "(t10) the FIRST sighting of a dirty tree is held (and pays its one reading)" \
  '[ -d "$wt_q" ]' "dirty checkout was removed"
after_first="$(cat "$ROOT/probe-count.txt" 2>/dev/null)"
RUN_TARGET=0 RUN_LO_CWD_PROBE="$ROOT/count-probe.sh" run_drainer_fg w
check "(t10) …and a SECOND tick over the same quarantined tree costs NO further reading" \
  '[ "$(cat "$ROOT/probe-count.txt" 2>/dev/null)" -eq "$after_first" ] && [ -d "$wt_q" ]' \
  "probes went $after_first → $(cat "$ROOT/probe-count.txt" 2>/dev/null) (want unchanged) · tree=$( [ -d "$wt_q" ] && echo present || echo gone )"

# ── (t11) THE DEGRADED PATH STILL PASSES THROUGH THE CLEANLINESS ARM (#2800 review, ISSUE 1 — P1) ──
# ⛔ THE SCOPE CONTRACT'S `T3` HAS TWO HALVES AND ONLY ONE WAS PINNED. `T3` reads "an unreadable/absent
# cwd probe read as 'no holder' — accepted ONLY with the `DEGRADED:` disclosure **and the cleanliness
# arm still in front of the `rm`**". (t5) and (t9) both use a CLEAN checkout, so they assert
# "degraded ⇒ still reclaims" and never "degraded ⇒ dirty still HOLDS". The natural edit a reader makes
# ("no witness ⇒ no point asking git either") therefore left the WHOLE SUITE GREEN while a dirty lane
# checkout — the exact data-loss class #2800 exists to close — was force-removed on every box without
# `/proc`+`lsof`. The fixture is (t3)'s tree (an untracked `WORK.md`, the only copy) under (t5)'s
# degraded environment.
reset_run
o_x="$ROOT/o-x"; ai_x="$ROOT/ai-x"; mkdir -p "$o_x/bg" "$ai_x/state/lanes"
wt_x="$ai_x/wt-drainer-ai-drain-888888-10-1"
git -C "$SEED" worktree add -f "$wt_x" "$SEED_REF" >/dev/null 2>&1
printf 'only-copy\n' >"$wt_x/WORK.md"                # uncommitted, untracked, the only copy
sleep 0 & dead_x=$!; wait "$dead_x" 2>/dev/null
printf '%s' "$dead_x" >"$ai_x/state/lanes/ai-drain-888888-10-1.pid"
printf '%s' "$dead_x" >"$wt_x.lane-pid"
printf '0\n' >"$o_x/bg/ai-drain-888888-10-1.rc"
RUN_TARGET=0 RUN_LO_MOD="$ROOT/no-such-live-ownership.sh" run_drainer_fg x
check "(t11) with NO cwd witness a DIRTY checkout is still HELD (the cleanliness arm is not skipped)" \
  '[ -d "$wt_x" ] && [ -f "$wt_x/WORK.md" ]' \
  "the only copy of WORK.md was deleted — the degraded path short-circuited the cleanliness gate"
check "(t11) …and the hold quotes the UNCOMMITTED WORK it refused to destroy" \
  'grep -q "UNCOMMITTED WORK (1 path(s), first: ?? WORK.md)" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep 'HELD:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -1)"
reset_run

# ── (t12) THE PROBE NEVER REPORTS ITSELF AS A HOLDER (#2800 review, ISSUE 2 — the contract's `R2`) ──
# ⛔ `R2` DECLARED ITS CATCH AS (i)/(g), AND THOSE ARMS CANNOT EXHIBIT THE FAILURE: the drainer runs
# from the suite dir while every reaped tree is `$ROOT/ai-*/wt-drainer-*`, so a probe fork whose cwd is
# the suite dir matches no checkout — deleting BOTH the `cd /` in `_cwd_rows` AND the whole `_own_chain`
# exclusion left the suite green. The hazard is real and it is the #1095 accumulation: on a box where the
# tick's cwd sits INSIDE a lane checkout, a probe that inherits that cwd lists ITSELF as the checkout's
# holder and refuses every removal for ever. `RUN_CWD` is the seam, and it is the only cwd at which the
# hazard exists: the drainer is run from the very checkout it is about to reap.
# ⛔ AND IT WAS RED ON LINUX AT `5bdf7bafa`, WHICH IS WHY THE THIRD ROW BELOW IS A PRODUCT DEFECT, NOT A
# FLAKE (review P2 at 6aee4539 read this arm as box-dependent). `_own_chain` is this process and its
# ANCESTORS, while every `$( )` witness fork is a DESCENDANT — measured: the "holder" the gate named was
# `_proc_cwd_holder`'s own fork (`ps -o ppid=` → the `_drain_holder` fork, cwd = the worktree). Closed by
# `_probe_neutral` plus the `cd /` inside each probe substitution, and row 1 is what reddens if either
# regresses.
# ⛔ ROW 1 STILL DEPENDS ON ONE THING THE BOX DECIDES — a process that is NOT this tick standing in the
# checkout legitimately holds the tree (the over-attribution the doc now declares). So the EXCLUSION is
# pinned hermetically in rows 2/3, on a FIXTURE `/proc` (the `PROC_ROOT` seam) that no real process can
# perturb, with OPPOSITE polarity so the pair cannot pass by excluding every row:
#   2. the planted row names a pid that IS in this tick's chain (this suite's own shell, an ancestor of
#      every tick it runs) ⇒ NOT a holder ⇒ the tree is REAPED.
#   3. the planted row names a STRANGER ⇒ IS a holder ⇒ the tree is HELD and named.
reset_run
o_y="$ROOT/o-y"; ai_y="$ROOT/ai-y"; mkdir -p "$o_y/bg" "$ai_y/state/lanes"
wt_y="$ai_y/wt-drainer-ai-drain-888888-11-1"
git -C "$SEED" worktree add -f "$wt_y" "$SEED_REF" >/dev/null 2>&1
sleep 0 & dead_y=$!; wait "$dead_y" 2>/dev/null                    # a clean tree whose lane is gone
printf '%s' "$dead_y" >"$ai_y/state/lanes/ai-drain-888888-11-1.pid"
printf '%s' "$dead_y" >"$wt_y.lane-pid"
printf '0\n' >"$o_y/bg/ai-drain-888888-11-1.rc"
RUN_TARGET=0 RUN_CWD="$wt_y" run_drainer_fg y
check "(t12) a tick whose OWN cwd is the checkout still reaps it (the probe never lists itself)" \
  '[ ! -d "$wt_y" ]' \
  "checkout still present — the probe (or this tick) was reported as its own holder; that latches every reap for ever (#1095)"
reset_run

# ── (t12) rows 2/3: the chain exclusion, on a FIXTURE /proc (hermetic — no real process can perturb it)
# The two witness MODULES are stubbed to "none" so the fixture table is the only thing that can answer:
# row 2 would otherwise pass because witness A said "none", not because the chain was excluded, and row 3
# would depend on the box's population to produce the holder the fixture is meant to provide.
cat >"$ROOT/t12-wt-none.sh" <<'WT_NONE_EOF'
wt_live_holders() { return 1; }
WT_NONE_EOF
cat >"$ROOT/t12-lo-none.sh" <<'LO_NONE_EOF'
# A parseable `<pid><TAB><abs>` row that matches no checkout: "the probe answered, nobody is here".
lo_cwd_rows() { printf '1\t/\n'; }
LO_NONE_EOF
fp="$ROOT/t12-fakeproc"
# <fixture> <worktree> <pid> — one symlink row, the shape `_proc_cwd_holder` reads (`ls -l <root>/<pid>/cwd`).
t12_proc_row() { mkdir -p "$1/$3"; ln -sfn "$(cd "$2" && pwd -P)" "$1/$3/cwd"; }
# ── row 2: a pid IN this tick's chain is never a holder ⇒ the clean tree IS reaped.
reset_run
o_y2="$ROOT/o-y2"; ai_y2="$ROOT/ai-y2"; mkdir -p "$o_y2/bg" "$ai_y2/state/lanes"
wt_y2="$ai_y2/wt-drainer-ai-drain-888888-12-1"
git -C "$SEED" worktree add -f "$wt_y2" "$SEED_REF" >/dev/null 2>&1
printf '%s' "$dead_y" >"$wt_y2.lane-pid"
printf '0\n' >"$o_y2/bg/ai-drain-888888-12-1.rc"
t12_proc_row "$fp" "$wt_y2" "$$"                                    # this suite's shell: an ANCESTOR of the tick
RUN_TARGET=0 RUN_PROC_ROOT="$fp" RUN_WTL="$ROOT/t12-wt-none.sh" RUN_LO_MOD="$ROOT/t12-lo-none.sh" run_drainer_fg y2
check "(t12) a table naming THIS TICK'S OWN CHAIN (a fixture row for an ancestor) is not a holder — the tree is reaped" \
  '[ ! -d "$wt_y2" ]' \
  "tree kept; holders named: $(grep -oE 'pid [0-9]+ has this checkout as its cwd|\\(pid [0-9]+\\)' "$ai_y2/logs/ai-drainer.log" 2>/dev/null | sort -u | tr '\n' ' ')"
# ── row 3: the SAME fixture shape, a pid OUTSIDE the chain ⇒ it IS a holder ⇒ the tree is HELD and NAMED.
# Without this the pair would be satisfied by an exclusion that drops every row — the destructive direction.
reset_run
o_y3="$ROOT/o-y3"; ai_y3="$ROOT/ai-y3"; mkdir -p "$o_y3/bg" "$ai_y3/state/lanes"
wt_y3="$ai_y3/wt-drainer-ai-drain-888888-12-2"
git -C "$SEED" worktree add -f "$wt_y3" "$SEED_REF" >/dev/null 2>&1
printf '%s' "$dead_y" >"$wt_y3.lane-pid"
printf '0\n' >"$o_y3/bg/ai-drain-888888-12-2.rc"
t12_proc_row "$fp" "$wt_y3" "424242"                                  # a pid no tick in this suite owns
RUN_TARGET=0 RUN_PROC_ROOT="$fp" RUN_WTL="$ROOT/t12-wt-none.sh" RUN_LO_MOD="$ROOT/t12-lo-none.sh" run_drainer_fg y3
check "(t12) …while the same table naming a STRANGER holds the tree AND names it (the exclusion is not 'drop every row')" \
  '[ -d "$wt_y3" ] && grep -q "pid 424242 has this checkout as its cwd" "$ai_y3/logs/ai-drainer.log"' \
  "tree=$( [ -d "$wt_y3" ] && echo present || echo gone ) · $(grep -E 'KEEP|HELD' "$ai_y3/logs/ai-drainer.log" 2>/dev/null | tail -1)"
reset_run

# ── (t6) EVERY DESTRUCTIVE PATH ROUTES THROUGH THE ONE GATE ─────────────────────────────────────
# The same shape `dispatch-teardown.test.sh` T6 pins for `wt_reap_if_empty`, for the same reason: a
# second caller of the mechanical removal is a SECOND teardown, and it would bypass the holder and
# cleanliness questions while every behaviour arm above stayed green (they all reach `_release_wt`).
check "(t6) the four removal paths call _release_wt, and NOTHING but it calls _rm_wt" \
  '[ "$(grep -cE "^[^#]*_rm_wt[ (]" "$DRAINER")" -eq 2 ] && [ "$(grep -cE "^[^#]*_release_wt \"" "$DRAINER")" -eq 4 ]' \
  "_rm_wt lines=$(grep -cE '^[^#]*_rm_wt[ (]' "$DRAINER") (want 2 = 1 def + the 1 call inside _release_wt) · _release_wt call sites=$(grep -cE '^[^#]*_release_wt "' "$DRAINER") (want 4: settle, reap, exit, pre-sidecar rollback)"
# ⛔ AND THE NAME-COUNT IS NOT THE CLAIM ABOVE IT (#2800 review P2, and round 2 showed the first fix was
# still defeatable). A text exclusion is not a location: a function whose body is `_rm_wt`'s two lines
# VERBATIM is filtered out wherever it lives, and the shapes an inline teardown really takes (`rm -rf
# "$w"` in `_reap_leftovers`, `rm -rf "$AI"/wt-*`, `worktree remove --force "$w"`) carry no
# `wt-drainer` token on the line. So the assertion is by LOCATION: `_rm_wt`'s body is cut out, and the
# lines left outside it must contain exactly the 8 removals this file legitimately owns — the 7
# lock/stage removals and the one `git worktree prune` — and none of them may name a lane tree.
awk '/^_rm_wt\(\) \{/{inb=1;next} inb&&/^\}/{inb=0;next} !inb' "$DRAINER" \
  | grep -E '^[^#]*(rm -rf|rm -fr|worktree remove|worktree prune)' >"$ROOT/drainer-verbs-outside-rmw.txt"
check "(t6) …and OUTSIDE _rm_wt's own body the removal verbs are exactly the 8 this file owns" \
  '[ "$(wc -l <"$ROOT/drainer-verbs-outside-rmw.txt")" -eq 8 ]' \
  "outside verbs: $(tr '\n' '|' <"$ROOT/drainer-verbs-outside-rmw.txt") (want 7 lock/stage removals + 1 worktree prune — a second teardown lands here)"
check "(t6) …and none of them names a lane tree (a copied/inline teardown cannot hide)" \
  '! grep -qF -e "\$AI" -e "\$w" -e "\$wt" -e "\$canon" -e "wt-drainer" -e "wt-" "$ROOT/drainer-verbs-outside-rmw.txt"' \
  "lane-tree targets: $(grep -nF -e '\$AI' -e '\$w' -e '\$wt' -e '\$canon' -e 'wt-drainer' -e 'wt-' "$ROOT/drainer-verbs-outside-rmw.txt" | tr '\n' ' ')"
reset_run

# ── (t13) THE EXIT PATH STATES THE NEW CONTRACT, NOT THE ONE THIS CHANGE REFUTES ──────────────────
# ⛔ A COMMENT IS THIS FILE'S DESIGN RECORD, AND THE BLOCK INTRODUCING THE EXIT PATH CONTRADICTED THE
# #2800 BLOCK ~700 LINES ABOVE IT (#2800 review round 5, P2). It said "The pid is the guard" and that
# the next tick "removes the tree once the pid is gone" — the exact premise #2800 exists to refute,
# and the edit that would reintroduce the P0 — four lines above a comment stating the opposite. So the
# contract is read, not assumed: the contiguous comment block that introduces `LANE_PIDS=()` must name
# the ONE gate and BOTH removal properties, and must not restate the refuted invariant. A maintainer
# who reinstates the old sentences (or deletes the block) reddens this, which is the point.
awk '/^LANE_PIDS=\(\)/{exit} /^#/{buf=buf $0 "\n"; next} {buf=""} END{printf "%s", buf}' "$DRAINER" \
  >"$ROOT/exit-contract.txt"
EXIT_CONTRACT="$(tr '\n' ' ' <"$ROOT/exit-contract.txt" | tr -s ' ')"
check "(t13) the exit path's contract names the ONE gate and BOTH removal properties" \
  '[ -s "$ROOT/exit-contract.txt" ] && grep -q "_release_wt" "$ROOT/exit-contract.txt" && grep -qi "only on disk" "$ROOT/exit-contract.txt"' \
  "block=[$EXIT_CONTRACT] (want the contiguous comment block above LANE_PIDS=() naming _release_wt and 'exists only on disk')"
check "(t13) …and it does not restate the refuted 'the pid is the guard' invariant" \
  '[ -n "$EXIT_CONTRACT" ] && ! grep -qi "the pid is the guard" <<<"$EXIT_CONTRACT" && ! grep -qi "once the pid is gone" <<<"$EXIT_CONTRACT"' \
  "still says: $(grep -oiE "the pid is the guard|once the pid is gone" <<<"$EXIT_CONTRACT" | tr '\n' ' ')"
reset_run

# ── (t14) A REMOVAL THAT MECHANICALLY FAILED IS NOT REPORTED AS A RELEASED HOLD ────────────────────
# ⛔ #2800 REVIEW ROUND 6, AND THE HALF OF THIS GATE THE SUITE COULD NOT SEE. `_rm_wt` ended with
# `log_line`, i.e. with `printf … >>"$LOG"`, so its exit status was the LOG WRITE's and not the
# REMOVAL's: on both mechanisms failing (a busy mount, EPERM on a parent, a read-only fs) it returned 0
# whenever the log was writable. Two decisions keyed on that status were therefore taken on a reading
# that cannot express failure — `RELEASED: … the hold is over` was printed for a tree that is still
# there, and `_release_wt` returned 0 so `REAPED:` counted it. The hold marker was also deleted BEFORE
# the removal was attempted, so a failed removal un-quarantined the tree: the next tick re-entered it as
# a FIRST sighting and logged a fresh `HELD:` transition, inverting the "named ONCE on its transition"
# contract in exactly the case that persists. On `origin/main` `_rm_wt`'s status was IGNORED, so the wart
# was inert; this diff is the first code to branch on it, which is why the pin is required here.
# Fixture: a tree QUARANTINED on tick 1 (an untracked only-copy), cleared by the operator, and then made
# mechanically unremovable (`chmod 500` ⇒ `git worktree remove --force` and `rm -rf` both fail).
reset_run
o_z="$ROOT/o-z"; ai_z="$ROOT/ai-z"; mkdir -p "$o_z/bg" "$ai_z/state/lanes"
wt_z="$ai_z/wt-drainer-ai-drain-888888-12-1"
git -C "$SEED" worktree add -f "$wt_z" "$SEED_REF" >/dev/null 2>&1
printf 'only-copy\n' >"$wt_z/WORK.md"                  # uncommitted, untracked, the only copy
sleep 0 & dead_z=$!; wait "$dead_z" 2>/dev/null          # a pid that is PROVABLY gone
printf '%s' "$dead_z" >"$ai_z/state/lanes/ai-drain-888888-12-1.pid"
printf '%s' "$dead_z" >"$wt_z.lane-pid"
printf '0\n' >"$o_z/bg/ai-drain-888888-12-1.rc"
RUN_TARGET=0 run_drainer_fg z
check "(t14) the fixture's FIRST tick quarantines the dirty tree (the hold marker is written)" \
  '[ -d "$wt_z" ] && [ -f "$wt_z.lane-held" ]' \
  "tree=$( [ -d "$wt_z" ] && echo present || echo gone ) marker=$( [ -f "$wt_z.lane-held" ] && echo yes || echo no )"
rm -f "$wt_z/WORK.md"                                    # the operator cleared the work: the tree is CLEAN
chmod 500 "$wt_z"                                        # …and neither removal mechanism can succeed
RUN_TARGET=0 run_drainer_fg z
check "(t14) a removal that FAILED is not announced as RELEASED (the status is the removal's, not the log write's)" \
  '! grep -q "RELEASED: leftover" "$LAST_AI/logs/ai-drainer.log" && [ -d "$wt_z" ]' \
  "$(grep -E 'RELEASED|WARN: could not remove' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -2 | tr '\n' ' ')"
check "(t14) …and the hold SURVIVES the failed removal, so the next tick does not re-latch it as a first sighting" \
  '[ -f "$wt_z.lane-held" ] && ! grep -q "RELEASED: leftover" "$LAST_AI/logs/ai-drainer.log"' \
  "marker=$( [ -f "$wt_z.lane-held" ] && echo yes || echo no ) — a failed removal must not un-quarantine the tree"
check "(t14) …and the mechanical failure is NAMED, not silent" \
  'grep -qF "WARN: could not remove the worktree at $wt_z" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -c 'WARN: could not remove' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) WARN line(s)"
# ⛔ #2800 REVIEW ROUND 7, THE AGGREGATE'S OWN CLAIM. The per-tree WARN was already honest; the TICK's
# summary was not: `_release_wt` returned 1 for a failed removal, i.e. into the same `h` bucket whose
# ONE line says "a live holder or uncommitted work was measured" — a cause this path measured NOT to
# exist. So an operator following the summary hunts a holder or a dirty tree instead of fixing the
# EPERM/mount, and a tree with no marker is counted as "quarantined". The failed tick must therefore
# claim the hold cause ZERO times: this fixture's tick 1 is a GENUINE hold (1 aggregate), tick 2 is a
# mechanical failure, so the count below is exactly the difference between the two causes.
check "(t14) …and the failed tick does NOT claim a holder or uncommitted work was measured (its cause is not the hold cause)" \
  '[ "$(grep -c "a live holder or uncommitted work was measured" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)" -eq 1 ]' \
  "hold-cause lines=$(grep -c 'a live holder or uncommitted work was measured' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null) (want 1: tick 1's genuine hold only — the failed tick must not add a second)"
check "(t14) …and it reports the failure as its OWN outcome (STUCK:), so a persistent failure cannot read as a reap or a hold" \
  'grep -qF "STUCK: 1 leftover worktree(s) could NOT be removed" "$LAST_AI/logs/ai-drainer.log"' \
  "outcomes=$(grep -oE 'REAPED: [0-9]+|HELD: [0-9]+ leftover|STUCK: [0-9]+ leftover' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tr '\n' ' ')"
# The fixture must not leak an unremovable directory into the suite's own cleanup.
chmod 700 "$wt_z" 2>/dev/null
reset_run

# ── (t15) A *FIRST-SIGHTING* REMOVAL THAT FAILED IS QUARANTINED, NOT RE-ENTERED AS A FIRST SIGHTING ──
# ⛔ #2800 REVIEW ROUND 7, SECONDARY (a). `(t14)` only ever reaches the failed-removal arm with the
# marker ALREADY present (`was_held=1`), so it cannot see this: on a FIRST sighting the pre-fix code
# wrote no marker at all, and both claims it printed — "the hold marker STAYS", "the quarantine stays" —
# were false for exactly the case that persists. The tree was then re-entered as a first sighting on
# every tick for as long as the failure lasted: the per-tick re-latch the marker exists to prevent.
# Fixture: a CLEAN checkout (so the gate clears it — unlike (t14), nothing holds it) that neither
# removal mechanism can delete, reached by the REAP (`_reap_leftovers`) alone — no lane RECORD, only the
# tree's `.lane-pid` sidecar — so the counting call is the one that meets the failure. (With a lane
# record the SETTLE meets it first, and on the next read the tree has already lost its gitlink: see the
# honest division asserted below.)
reset_run
# ⛔ ITS OWN TAG, NOT (t12)'s (`y`). Both arms used `y`, so the log this arm greps carried (t12)'s ticks
# too: once (t12)'s tick reaped its tree it logged `REAPED: 1 leftover worktree(s)`, and the two
# "no reaped claim" rows below then matched ANOTHER arm's line and reddened on a correct tick (measured
# on Linux at 5bdf7bafa: reaped=1 with this arm's own tick clean). An arm that asserts on a LOG must own
# that log.
o_y4="$ROOT/o-y4"; ai_y4="$ROOT/ai-y4"; mkdir -p "$o_y4/bg" "$ai_y4/state/lanes"
wt_y4="$ai_y4/wt-drainer-ai-drain-999999-13-1"
git -C "$SEED" worktree add -f "$wt_y4" "$SEED_REF" >/dev/null 2>&1
chmod 500 "$wt_y4"                                     # clean, and unremovable by BOTH mechanisms
sleep 0 & dead_y=$!; wait "$dead_y" 2>/dev/null          # a pid that is PROVABLY gone
printf '%s' "$dead_y" >"$wt_y4.lane-pid"                 # the reaper's own evidence; NO lane record
RUN_TARGET=0 run_drainer_fg y4
check "(t15) a FIRST-sighting removal that FAILED still WRITES the quarantine marker (so the next tick does not re-enter it as a first sighting)" \
  '[ -d "$wt_y4" ] && [ -f "$wt_y4.lane-held" ]' \
  "tree=$( [ -d "$wt_y4" ] && echo present || echo gone ) marker=$( [ -f "$wt_y4.lane-held" ] && echo yes || echo no )"
check "(t15) …and the marker names the FAILURE, not a hold that was never measured" \
  'grep -q "the removal itself FAILED" "$wt_y4.lane-held" && ! grep -q "LIVE process still holds it\|UNCOMMITTED WORK\|could not be read" "$wt_y4.lane-held"' \
  "marker=[$(head -1 "$wt_y4.lane-held" 2>/dev/null)]"
check "(t15) …and that first tick classifies it STUCK, not quarantined — a failure is not a hold cause" \
  'grep -qF "STUCK: 1 leftover worktree(s) could NOT be removed" "$ai_y4/logs/ai-drainer.log" && ! grep -q "a live holder or uncommitted work was measured" "$ai_y4/logs/ai-drainer.log" && ! grep -q "REAPED: " "$ai_y4/logs/ai-drainer.log"' \
  "outcomes=$(grep -oE 'REAPED: [0-9]+|HELD: [0-9]+ leftover|STUCK: [0-9]+ leftover|UNVERIFIABLE: [0-9]+' "$ai_y4/logs/ai-drainer.log" 2>/dev/null | tr '\n' ' ')"
RUN_TARGET=0 run_drainer_fg y4
# The SECOND tick is an HONEST hold, not a re-latch: `git worktree remove --force` destroys the gitlink
# even when it cannot delete the directory, so the tree now carries a `.git` it cannot read through —
# CANNOT-VERIFY, the round-1 P0 posture. What must NOT happen is a fresh first-sighting transition: the
# marker written above is what keeps it a CONTINUATION of the same tree.
check "(t15) …so the retry is a CONTINUATION (marker survives, no fresh first-sighting HELD transition, no reaped claim)" \
  '[ -f "$wt_y4.lane-held" ] && [ "$(grep -c "HELD: leftover worktree" "$ai_y4/logs/ai-drainer.log" 2>/dev/null)" -eq 0 ] && ! grep -q "REAPED: " "$ai_y4/logs/ai-drainer.log"' \
  "marker=$( [ -f "$wt_y4.lane-held" ] && echo yes || echo no ) first-sighting-transitions=$(grep -c 'HELD: leftover worktree' "$ai_y4/logs/ai-drainer.log" 2>/dev/null) (want 0) reaped=$(grep -c 'REAPED: ' "$ai_y4/logs/ai-drainer.log" 2>/dev/null)"
# The fixture must not leak an unremovable directory into the suite's own cleanup.
chmod 700 "$wt_y4" 2>/dev/null
reset_run


reset_run
# ── ARM (j): the SLICE ROTATES ACROSS TICKS AND WRAPS ───────────────────────────────────────
RUN_TARGET=1 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=20
for i in 1 2 3; do
  run_drainer_fg d
  cp "$LAST_AI/state/drainer-brief.md" "$ROOT/brief-$i.md" 2>/dev/null
done
off() { sed -n 's/.*Start at PR offset \*\*\([0-9][0-9]*\)\*\*.*/\1/p' "$1" 2>/dev/null | head -1; }
check "(j) pass 1 starts at offset 0"  '[ "$(off "$ROOT/brief-1.md")" = "0" ]'  "$(off "$ROOT/brief-1.md")"
check "(j) pass 2 advances to offset 10" '[ "$(off "$ROOT/brief-2.md")" = "10" ]' "$(off "$ROOT/brief-2.md")"
check "(j) pass 3 WRAPS back to offset 0" '[ "$(off "$ROOT/brief-3.md")" = "0" ]' "$(off "$ROOT/brief-3.md")"

reset_run
# ── ARM (k): a non-numeric LANE_TIMEOUT must not disable the tick ───────────────────────────
# `LANE_TIMEOUT=30m` used to leave a derived bound unset (bash: "value too great for base") and the
# `set -u` read of it killed the tick mid-lock. The value is still validated, and the tick still runs.
RUN_TARGET=1 RUN_LANE_TIMEOUT=30m
run_drainer_fg k
check "(k) a non-numeric LANE_TIMEOUT still dispatches, and the bad value is reported" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 1 ] && grep -q "WARN: LANE_TIMEOUT=.*is not a whole number" "$LAST_AI/logs/ai-drainer.log"' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"

reset_run
# ── ARM (n): THE GENERATED BRIEF PASSES THE DISPATCHER'S OWN GATE ───────────────────────────
# ⛔ THE BRIEF IS NOT PROSE, IT IS AN INPUT TO A GATE. `nonblocking-dispatch.sh` runs
# `brief-gate.sh --check <brief> worker` BEFORE the fork and exits 80 without a `## RESEARCH FIRST`
# section and a `CONTRADICTION TEST:` line (#2258). A brief without them is REFUSED at the dispatch
# path, so on any box using the versioned dispatcher every drainer lane would die with "dispatcher
# refused" and the top-up would never run — while a fake dispatcher in a test fixture happily accepts
# it. So the arm pipes the REAL generated brief through the REAL gate.
GATE="$HERE/brief-gate.sh"
RUN_TARGET=1 FAKE_LANE_SECS=0
run_drainer_fg n
brief_n="$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null | head -1)"
if [ -f "$GATE" ]; then
  bash "$GATE" --check "$brief_n" worker >/dev/null 2>&1; grc=$?
  check "(n) the generated brief PASSES brief-gate.sh --check <brief> worker" '[ "$grc" -eq 0 ]' "gate rc=$grc on ${brief_n:-<no brief>}"
  # …and the arm is not vacuous: the same gate REFUSES a brief with the block stripped.
  sed '/RESEARCH FIRST/,$d' "$brief_n" >"$ROOT/brief-nogate.md" 2>/dev/null
  bash "$GATE" --check "$ROOT/brief-nogate.md" worker >/dev/null 2>&1; grc2=$?
  check "(n) non-vacuity: the same gate REFUSES the brief with the block stripped" '[ "$grc2" -ne 0 ]' "gate rc=$grc2"
else
  bad "(n) brief-gate.sh missing at $GATE"
fi

reset_run
# ── ARM (o): A LIVE LANE'S WINDOW IS NEVER REUSED BY A LATER TICK ───────────────────────────
# ⛔ THE DEFECT THIS ARM EXISTS FOR: the ring clamp bounds ONE tick's fan-out but not disjointness
# ACROSS ticks. A lane keeps its window for up to LANE_TIMEOUT (36000 s — the agent-infra#4034 seam,
# ~30 ticks at the shipped 20 m cadence — so a ring of windows can be held for a whole shift), so with target 3
# and SLICE_TOTAL=30/SLICE_WIDTH=10 (3 windows), tick 2 walks the ring back to the offsets tick 1's
# still-running lanes hold and hands them to NEW lanes — two lanes per window, two reviews per head.
# ⛔ TARGET 6 ON A 3-WINDOW RING, ON PURPOSE: with target == 3 the second tick has nothing to add
# whether or not held windows are respected (`n = target − alive = 0`), so the arm would pass on the
# MUTATION too. Above the ring, a tick that ignored the held set would issue 3 more.
RUN_TARGET=6 FAKE_LANE_SECS=40 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30
run_drainer_fg o
RUN_TARGET=6 FAKE_LANE_SECS=0
run_drainer_fg o                      # the lanes are STILL LIVE; the ring has no free window
check "(o) tick 1 took all 3 windows" \
  '[ "$(sed -n "s/.*slice-offset=\([0-9]*\).*/\1/p" "$LAST_AI/logs/ai-drainer.log" | sort -u | wc -l | tr -d " ")" -eq 3 ]' \
  "$(sed -n 's/.*slice-offset=\([0-9]*\).*/\1/p' "$LAST_AI/logs/ai-drainer.log" | tr '\n' ' ')"
check "(o) the next tick does NOT re-issue a window a LIVE lane holds" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 3 ] && grep -q "free_windows=0/3" "$LAST_AI/logs/ai-drainer.log"' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") — $(grep -E "SKIP|NOTE" "$LAST_AI/logs/ai-drainer.log" | tail -1)"

reset_run
# ── ARM (4473-a): THE RING IS FILTERED BY THE QUEUE, NOT ONLY BY ITS OWN WIDTH ────────────────
# ⛔ THE DEFECT (agent-infra#4473): `n` was clamped to the number of windows and to the FREE windows,
# but never to the number of PRs that EXIST — so a SHORT backlog dispatched lanes into windows that
# provably held nothing. And those lanes did not idle: they CONVERGED on the same PRs (measured —
# lanes at offset 0 and offset 10 running the identical `for n in 4471 4442 4429 4389 4383` loop), so
# the ring's ONE guarantee (two lanes never work the same PRs) failed on exactly the ticks it exists
# to protect. 3 windows (0,10,20) against a 12-PR queue: window 20 starts past the end of a 12-item
# list, so only 0 and 10 may be handed out — the tick must dispatch 2, never 3.
RUN_TARGET=6 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30 RUN_OPEN_PRS=12
run_drainer_fg k4473a
check "(4473-a) a window whose start is past the end of the queue is NOT dispatched" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ] && [ "$(sed -n "s/.*slice-offset=\([0-9]*\).*/\1/p" "$LAST_AI/logs/ai-drainer.log" | sort -n | tr "\n" " ")" = "0 10 " ]' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") offsets=$(sed -n 's/.*slice-offset=\([0-9]*\).*/\1/p' "$LAST_AI/logs/ai-drainer.log" | tr '\n' ' ')"
check "(4473-a) …and the tick NAMES the queue it filtered by, so an operator need not guess" \
  'grep -q "queue=12" "$LAST_AI/logs/ai-drainer.log" && grep -q "start at or past the end of the 12-PR queue" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'start at or past|queue=12' "$LAST_AI/logs/ai-drainer.log" | tail -1)"

reset_run
# ── ARM (4473-b): AN EMPTY QUEUE DISPATCHES NOTHING (a PARSED 0 CLOSES THE RING) ────────────────
# The sharpest shape of the defect: zero PRs, a 3-window ring, target 6 — pre-fix this dispatched 3
# lanes that then all worked the (empty) same list. `0` is the one reading that must close the ring,
# and it is distinguished from UNREADABLE by ARM (4473-c) below.
RUN_TARGET=6 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30 RUN_OPEN_PRS=0
run_drainer_fg k4473b
check "(4473-b) a parsed 0 dispatches NO lane and says why" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] && grep -q "SKIP: nothing to add" "$LAST_AI/logs/ai-drainer.log" && grep -q "queue=0" "$LAST_AI/logs/ai-drainer.log" && grep -q "past_queue=3" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep 'SKIP' "$LAST_AI/logs/ai-drainer.log" | tail -1)"

reset_run
# ── ARM (4473-c): WITH NO SEAM THE QUEUE IS READ FROM spawn-gate.sh — AND UNREADABLE IS NOT ZERO ──
# Two halves of ONE decision read in opposite directions, which is why they share an arm: a module that
# CAN answer must be used, and a module that CANNOT answer must not be mistaken for an empty queue. A
# lost read interpreted as `0` would silently stop the whole fleet on one gh blip; a lost read
# interpreted as "dispatch everything" costs one wasteful tick. Only a PARSED 0 closes the ring.
mkdir -p "$ROOT/o-k4473c" "$ROOT/o-k4473d"
printf '%s\n' \
  'disk_free_mb() { printf "10000"; }' \
  'disk_lane_costs() { printf "1 0 0"; }' \
  'disk_lane_need() { printf "1000"; }' \
  'land_backlog_open() { printf "12"; }' \
  > "$ROOT/o-k4473c/spawn-gate.sh"
printf '%s\n' \
  'disk_free_mb() { printf "10000"; }' \
  'disk_lane_costs() { printf "1 0 0"; }' \
  'disk_lane_need() { printf "1000"; }' \
  > "$ROOT/o-k4473d/spawn-gate.sh"        # NO land_backlog_open — the queue read cannot be answered
RUN_TARGET=6 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30 RUN_NO_OPEN_PRS=1 RUN_SPAWN_GATE_MOD="$ROOT/o-k4473c/spawn-gate.sh"
run_drainer_fg k4473c
check "(4473-c) an unstated OPEN_PRS is READ from spawn-gate.sh and filters the ring (2 of 3 windows)" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ] && grep -q "queue=12" "$LAST_AI/logs/ai-drainer.log"' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep -o 'queue=[A-Za-z0-9]*' "$LAST_AI/logs/ai-drainer.log" | tail -1)"
RUN_TARGET=6 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30 RUN_NO_OPEN_PRS=1 RUN_SPAWN_GATE_MOD="$ROOT/o-k4473d/spawn-gate.sh"
run_drainer_fg k4473d
check "(4473-c) …and an UNREADABLE count is NOT an empty queue: the tick still dispatches and WARNS" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 3 ] && grep -q "WARN: open-PR count unreadable" "$LAST_AI/logs/ai-drainer.log" && ! grep -q "queue=0" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep -E 'unreadable|queue=' "$LAST_AI/logs/ai-drainer.log" | tail -1)"

reset_run
# ── ARM (4473-d): A MALFORMED SEAM IS NOT A PARSED 0 ──────────────────────────────────────────
# `OPEN_PRS=abc` must never be read as "no PRs" — that would stop every dispatch silently, the exact
# failure the unreadable arm above forbids for the measured path. It is repaired to the measured read
# with a WARN, the direction `spawn-gate.sh`'s own `is_num` takes.
RUN_TARGET=6 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30 RUN_OPEN_PRS=abc RUN_SPAWN_GATE_MOD="$ROOT/o-k4473c/spawn-gate.sh"
run_drainer_fg k4473dd          # its OWN tag: a shared tag accumulates dispatched lines across arms
# ⛔ GREP THE WARN WITHOUT THE SEAM'S QUOTES: the assertion below is itself a SINGLE-QUOTED string,
# so an inner `'abc'` would be stripped by the shell and the pattern would never match the log (measured:
# the arm failed while the WARN was demonstrably present). Two quote-free greps say the same thing.
check "(4473-d) OPEN_PRS=abc WARNS and falls back to the measured read — never a silent 0" \
  '[ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ] && grep -q "WARN: OPEN_PRS=" "$LAST_AI/logs/ai-drainer.log" && grep -q "abc.*is not a count" "$LAST_AI/logs/ai-drainer.log" && grep -q "queue=12" "$LAST_AI/logs/ai-drainer.log"' \
  "dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log") $(grep -E 'OPEN_PRS=|queue=' "$LAST_AI/logs/ai-drainer.log" | tr '\n' ' ')"

reset_run
# ── ARM (p): A SETTLED LANE'S FAILURE SURVIVES A SKIP (the false PASS) ──────────────────────
# ⛔ The at-target path is the NORMAL steady state, and it used to `exit 0` BEFORE the settle's verdict
# was read: a lane that exited 3 was logged FAIL and the unit still reported success.
o="$ROOT/o-p"; ai="$ROOT/ai-p"; mkdir -p "$o/bg" "$ai/state/lanes"
printf '999999' >"$ai/state/lanes/ai-drain-dead-1.pid"          # a dead lane's record
printf '10' >"$ai/state/lanes/ai-drain-dead-1.slice"
printf '3\n' >"$o/bg/ai-drain-dead-1.rc"                          # …that exited 3
RUN_TARGET=0 FAKE_LANE_SECS=0
run_drainer_fg p
check "(p) at target with a settled FAILURE the tick exits 1 (no false PASS)" \
  '[ "$LAST_RC" -ne 0 ] && grep -q "exited 3" "$ai/logs/ai-drainer.log" && grep -q "SKIP: nothing to add" "$ai/logs/ai-drainer.log"' \
  "rc=$LAST_RC · $(grep -E "exited 3|SKIP: nothing to add" "$ai/logs/ai-drainer.log" | tr '\n' ' ')"

reset_run
# ── ARM (q): AN UNREADABLE `ps` COUNTS A LANE AS ALIVE (the census is fail-closed) ──────────
# The census is the ONLY thing bounding the lane total now (the lock no longer is), so a pidfile whose
# command line cannot be read must count as a lane. `PS=/bin/false` is exactly "the probe cannot
# answer", which is what a missing `ps` under a unit's PATH, `hidepid`, or another uid looks like.
o="$ROOT/o-q"; ai="$ROOT/ai-q"; mkdir -p "$o/bg" "$ai"
bash "$ROOT/nonblocking-dispatch.sh" 60 0 /dev/null & q1=$!
bash "$ROOT/nonblocking-dispatch.sh" 60 0 /dev/null & q2=$!
echo "$q1" >>"$ROOT/pids"; echo "$q2" >>"$ROOT/pids"
printf '%s' "$q1" >"$o/bg/lane-a.pid"; printf '%s' "$q2" >"$o/bg/lane-b.pid"
RUN_TARGET=2 RUN_PS=/bin/false
run_drainer_fg q
check "(q) an unreadable command line counts as a LIVE lane (2 alive, target 2 → 0 added)" \
  '[ "$LAST_RC" -eq 0 ] && grep -q "alive=2 (dispatcher=2" "$ai/logs/ai-drainer.log" && [ "$(dispatched "$ai/logs/ai-drainer.log")" -eq 0 ]' \
  "$(grep -E "alive=|DISPATCHED" "$ai/logs/ai-drainer.log" | head -1)"
wait "$q1" "$q2" 2>/dev/null

# ── ARM (r): AN EMPTY LAUNCHER TABLE IS NOT "NO WORKERS" ────────────────────────────────────
# `wt_count` is `wt_table | awk … END{print n+0}`, so an aborted table prints a valid `0` — which the
# drainer would read as "no launcher workers" and dispatch on top of the live ones. The cross-check is
# the worker records this box has: an EMPTY table while records exist is a FAULT (fail closed); an
# empty table with no records is a genuinely empty box (dispatch normally, not a permanent red).
cat >"$STUB/worker-terminal.sh" <<'WT_EOF'
WT_TREE_PY="stub"; WT_WS_PY="stub"
wt_table() { printf ''; }
wt_count() { printf '0\n'; }
WT_EOF
RUN_WT_MOD="$STUB/worker-terminal.sh" RUN_TARGET=2
o="$ROOT/o-r"; ai="$ROOT/ai-r"; mkdir -p "$o/bg" "$o/state" "$ai"
printf '#!/bin/sh\n' >"$o/state/run-lane-1.sh"
run_drainer_fg r
check "(r) an EMPTY table with a worker record present FAILS the tick (never 0-alive)" \
  '[ "$LAST_RC" -ne 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 0 ] \
     && grep -q "returned an EMPTY table" "$LAST_AI/logs/ai-drainer.log"' "rc=$LAST_RC"
rm -f "$o/state/run-lane-1.sh"
run_drainer_fg r
check "(r) …and an empty table with NO records still dispatches (not a permanent red)" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" -eq 2 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
RESET_BEFORE_R=1

reset_run
# ── ARM (l): TWO TICKS AT ONCE → ONE OF THEM DISPATCHES (the lock is still a lock) ──────────
# Without the lock, BOTH ticks compute `target − alive` from the same reading and each dispatches the
# full remainder — a double dispatch, which is what the old lane-lifetime lock was (wrongly) buying.
o="$ROOT/o-l"; ai="$ROOT/ai-l"; mkdir -p "$o/bg" "$ai"
FAKE_DISPATCH_SLEEP=2 FAKE_LANE_SECS=10 RUN_TARGET=3
( O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
  WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=3 LANE_TIMEOUT=60 FAKE_DISPATCH_SLEEP=2 \
  FAKE_LANE_SECS=10 RC_GRACE_S=1 bash "$DRAINER" >/dev/null 2>&1 & echo "$!" >>"$ROOT/pids" )
wait_for_path "$ai/state/ai-drainer.lock" 60 || bad "(l) the first tick never took the lock"
O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
  WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=3 LANE_TIMEOUT=60 FAKE_DISPATCH_SLEEP=2 \
  FAKE_LANE_SECS=10 RC_GRACE_S=1 bash "$DRAINER" >/dev/null 2>&1
check "(l) the second tick SKIPS on the lock" \
  'grep -q "SKIP: drainer already running" "$ai/logs/ai-drainer.log"' \
  "$(grep -E "SKIP|START" "$ai/logs/ai-drainer.log" | tr '\n' ' ')"
# Poll for the FIRST tick to finish its loop: it blocks FAKE_DISPATCH_SLEEP=2 per lane, so a fixed
# sleep would count a half-dispatched tick and report a top-up defect that is a fixture race.
i=0; while [ "$i" -lt 100 ]; do
  [ "$(dispatched "$ai/logs/ai-drainer.log")" -ge 3 ] && break
  sleep 0.3; i=$((i + 1))
done
sleep 1
check "(l) exactly ONE tick dispatched, and it dispatched the full target" \
  '[ "$(grep -c "START:" "$ai/logs/ai-drainer.log")" -eq 1 ] && [ "$(dispatched "$ai/logs/ai-drainer.log")" -eq 3 ]' \
  "starts=$(grep -c "START:" "$ai/logs/ai-drainer.log") dispatched=$(dispatched "$ai/logs/ai-drainer.log")"

reset_run
# ── ARM (m): THREE TICKS RACING OVER ONE STALE LOCK → STILL ONE DISPATCHING TICK ────────────
# The measured race: with `rm -rf "$LOCK"; mkdir "$LOCK"` BOTH contenders reclaim, B deletes A's fresh
# lock, and both dispatch. `mv` can only succeed once.
o="$ROOT/o-m2"; ai="$ROOT/ai-m2"; mkdir -p "$o/bg" "$ai/state"
mkdir -p "$ai/state/ai-drainer.lock"; printf '999999' >"$ai/state/ai-drainer.lock/pid"   # dead holder
: >"$ROOT/pids-m"
for i in 1 2 3; do
  ( O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
    NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
    WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=2 LANE_TIMEOUT=60 \
    FAKE_LANE_SECS=90 RC_GRACE_S=1 bash "$DRAINER" >/dev/null 2>&1 & echo "$!" >>"$ROOT/pids-m" ) 2>/dev/null
done
i=0; while [ "$i" -lt 100 ]; do
  # ⛔ `grep -c` PRINTS `0` AND EXITS 1, so `|| echo 0` appended a SECOND `0` and the `[ … -ge 1 ]`
  # below died with "integer expression expected" — the loop then polled to its bound instead of
  # breaking early. Slow, not wrong, which is why it survived (#3882 review, pre-existing).
  n="$(grep -c 'START:' "$ai/logs/ai-drainer.log" 2>/dev/null)" || n=0
  [ "$n" -ge 1 ] && break
  sleep 0.2; i=$((i + 1))
done
# ⛔ WAIT FOR THE CONTENDERS TO EXIT, NOT FOR A FIXED WINDOW (review round 3). Each tick now also takes
# the fleet reading (a `git ls-remote`, a provider probe, an `awk` pass) before its guards, so a fixed
# `sleep 2` that was ample when a tick only probed the local box can close while a slow contender is
# still inside its guard — measured 1 red in 4 runs on this branch, 0 in 2 on the pre-change tree. The
# determinate event is EXIT; the bound only stops a hung tick from hanging the suite.
for pid in $(cat "$ROOT/pids-m" 2>/dev/null); do
  i=0; while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.2; i=$((i + 1)); done
done
check "(m) three ticks racing over ONE stale lock dispatch from exactly ONE of them" \
  'n="$(grep -c "START:" "$ai/logs/ai-drainer.log" 2>/dev/null)" || n=0; [ "$n" -eq 1 ] && [ "$(dispatched "$ai/logs/ai-drainer.log")" -eq 2 ]' \
  "starts=$(grep -c 'START:' "$ai/logs/ai-drainer.log" 2>/dev/null) dispatched=$(dispatched "$ai/logs/ai-drainer.log")"

reset_run
# ── NON-VACUITY: remove the top-up loop (n=1) and arm (a) MUST fail ─────────────────────────
# The mutation is the DEFECT ITSELF — "one lane per tick" — injected at the shipped marker. If arm (a)
# still passed here, its three dispatched lanes would be proving nothing about top-up.
MUT="$ROOT/ai-drainer-oneshot.sh"
awk '/──8<── topup-loop/{print; print "n=1   # MUTATION: one lane per tick (the #2639 shape)"; next} {print}' \
  "$DRAINER" >"$MUT"
check "mutation: n=1 was injected at the topup-loop marker" \
  'grep -q "^n=1   # MUTATION" "$MUT" && [ -s "$MUT" ]'
RUN_TARGET=3 FAKE_LANE_SECS=10
run_drainer_fg mut "$MUT"
n_mut="$(dispatched "$LAST_AI/logs/ai-drainer.log")"
check "non-vacuity: with the top-up removed arm (a) FAILS (1 lane, not 3)" \
  '[ "${n_mut:-0}" -eq 1 ]' "dispatched=$n_mut (if this is 3, arm (a) is vacuous)"

# ── NON-VACUITY (HELD WINDOWS): ignore what LIVE lanes hold and arm (o) MUST fail ───────────
MUTH="$ROOT/ai-drainer-heldblind.sh"
python3 - "$DRAINER" "$MUTH" <<'PYEOF'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
old = """  case "$held" in
    *" $off "*) : ;;                    # a live lane is working it — not this tick's to give
    *) FREE+=("$off") ;;
  esac"""
new = """  FREE+=("$off")   # MUTATION: held windows ignored"""
assert old in s, "the held-window skip is not in the shipped script"
open(dst, "w").write(s.replace(old, new))
PYEOF
check "mutation: the held-window skip was removed from the copy" \
  'grep -q "MUTATION: held windows ignored" "$MUTH"' 2>/dev/null
if [ -s "$MUTH" ]; then
  mo2="$ROOT/o-mh"; mai2="$ROOT/ai-mh"; mkdir -p "$mo2/bg" "$mai2"
  RUN_TARGET=6 FAKE_LANE_SECS=40 RUN_SLICE_WIDTH=10 RUN_SLICE_TOTAL=30
  ( O="$mo2" AI="$mai2" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
    NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
    WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=6 LANE_TIMEOUT=60 SLICE_WIDTH=10 \
    SLICE_TOTAL=30 FAKE_LANE_SECS=40 RC_GRACE_S=1 bash "$MUTH" >/dev/null 2>&1 )
  O="$mo2" AI="$mai2" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
    NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
    WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=6 LANE_TIMEOUT=60 SLICE_WIDTH=10 \
    SLICE_TOTAL=30 FAKE_LANE_SECS=0 RC_GRACE_S=1 bash "$MUTH" >/dev/null 2>&1
  check "non-vacuity: ignoring held windows re-issues them (so arm (o) can fail)" \
    '[ "$(dispatched "$mai2/logs/ai-drainer.log")" -ge 6 ]' \
    "dispatched=$(dispatched "$mai2/logs/ai-drainer.log") offsets=$(sed -n "s/.*slice-offset=\([0-9]*\).*/\1/p" "$mai2/logs/ai-drainer.log" | tr "\n" " ")"
  FAKE_LANE_SECS=0
else
  bad "non-vacuity(held): the mutation copy was not produced"
fi

# ── NON-VACUITY (LOCK): with the lock block deleted, TWO ticks dispatch ──────────────────────
# The companion of the top-up mutation: arm (l) says two ticks dispatch from one, so the same two ticks
# are re-run against a copy with the lock block removed and must then BOTH dispatch — otherwise arm (l)
# would pass whether or not the lock exists.
MUTL="$ROOT/ai-drainer-nolock.sh"
awk '/──8<── lock-guard/{skip=1} !skip{print} /──8<── \/lock-guard/{skip=0; print ""}' "$DRAINER" >"$MUTL"
check "mutation: the lock block was actually removed from the copy" \
  '! grep -q "_lock_claim()" "$MUTL" && [ -s "$MUTL" ]'
o="$ROOT/o-ml"; ai="$ROOT/ai-ml"; mkdir -p "$o/bg" "$ai"
FAKE_DISPATCH_SLEEP=2 FAKE_LANE_SECS=30
( O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
  WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=1 LANE_TIMEOUT=60 \
  FAKE_DISPATCH_SLEEP=2 FAKE_LANE_SECS=30 RC_GRACE_S=1 bash "$MUTL" >/dev/null 2>&1 & echo "$!" >>"$ROOT/pids" )
sleep 1
O="$o" AI="$ai" DISPATCH="$DISPATCH" SEED_REPO="$SEED" SEED_REF="$SEED_REF" \
  NCPU=4 MEM_AVAIL_MB=8192 LOAD1_100=100 SWAP_TOTAL_MB=9999 SWAP_FREE_MB=9999 \
  WT_MOD="$ROOT/no-such-worker-terminal.sh" TARGET_LANES=1 LANE_TIMEOUT=60 \
  FAKE_DISPATCH_SLEEP=2 FAKE_LANE_SECS=30 RC_GRACE_S=1 bash "$MUTL" >/dev/null 2>&1
check "non-vacuity: without the lock TWO ticks start lanes (so arm (l) can fail)" \
  '[ "$(dispatched "$ai/logs/ai-drainer.log")" -ge 2 ]' \
  "dispatched=$(dispatched "$ai/logs/ai-drainer.log") (the lock, not the fixture, is what makes (l) pass)"
FAKE_DISPATCH_SLEEP=0

# ── the TIMER INSTALLER's refusals (a false PASS here installs an inert job) ─────────────────
# ── (u1) THE `[Service]` SCALAR GRAMMAR: what systemd will ACTUALLY do with User= / KillMode= ────
# ⛔ THIS IS THE FOUNDATION BOTH ISSUES STAND ON (agent-infra#4454 + #4450). A reader that grades a
# directive by SPELLING (one anchored `grep`, one line shape) certifies values systemd never compiles:
# a `User=` under `[Unit]`, a headerless drop-in, a `Key = value` with whitespace — every one of those
# is a directive the manager IGNORES or a form it accepts, and the two are indistinguishable to a text
# match. So the arms below drive the SHIPPED parser with the texts systemd itself distinguishes
# (systemd.exec(5), systemd.unit(5), systemd.syntax(7)) rather than re-stating its rules here.
echo "== systemd [Service] scalar directives (#4454/#4450) =="
UNITPARSE="$HERE/../lib/systemd-unit-parse.sh"
_gu() { ( . "$UNITPARSE"; effective_user "$1" ); }
_gk() { ( . "$UNITPARSE"; effective_killmode "$1" ); }
check "(u1) a plain [Service] directive reads as ok:cmux" \
  '[ "$(_gu "$(printf "[Service]\nUser=cmux\n")")" = "ok:cmux" ]' \
  "read=$(_gu "$(printf '[Service]\nUser=cmux\n')")"
check "(u1) …and KillMode=process reads as ok:process" '[ "$(_gk "$(printf "[Service]\nKillMode=process\n")")" = "ok:process" ]'
# ⛔ SECTION SCOPING, BOTH WAYS. A directive under a header systemd does not honour for it is a silent
# skip, so grading it certifies a value the unit never has.
check "(u1) the same directive under [Unit] is NOT read (systemd ignores it there) — the answer is 'unset'" \
  '[ "$(_gu "$(printf "[Unit]\nUser=root\n[Service]\nExecStart=/bin/true\n")")" = "unset" ]'
check "(u1) …and a stale User= under [Install] after a [Service] one does not override it" \
  '[ "$(_gu "$(printf "[Service]\nUser=cmux\n[Install]\nUser=root\n")")" = "ok:cmux" ]'
# ⛔ LAST ONE WINS ACROSS FILES (systemd.unit(5): drop-ins are parsed AFTER the unit). `[]` is the
# per-FILE boundary `unit_text_from_files` emits, so a drop-in can override — and a HEADERLESS drop-in
# cannot, because its line belongs to no section and systemd drops it.
check "(u1) a drop-in's directive overrides the unit's (last wins across files)" \
  '[ "$(_gu "$(printf "[]\n[Service]\nUser=cmux\n[]\n[Service]\nUser=ops\n")")" = "ok:ops" ]'
check "(u1) …but a HEADERLESS drop-in is DROPPED — its User= cannot override the unit's" \
  '[ "$(_gu "$(printf "[]\n[Service]\nUser=cmux\n[]\nUser=root\n")")" = "ok:cmux" ]'
# ⛔ THE SPELLINGS systemd ACCEPTS, each of which a line-shape match misses:
check "(u1) whitespace around the '=' is legal systemd ('KillMode = process')" \
  '[ "$(_gk "$(printf "[Service]\nKillMode = process\n")")" = "ok:process" ]'
check "(u1) TRAILING whitespace is not part of the value ('User=cmux   ' is still a username)" \
  '[ "$(_gu "$(printf "[Service]\nUser=cmux   \n")")" = "ok:cmux" ]'
check "(u1) an EMPTY assignment is its own token ('empty'), not 'unset' and not a value" \
  '[ "$(_gu "$(printf "[Service]\nUser=\n")")" = "empty" ]'
check "(u1) a backslash CONTINUATION joins the lines first, so the directive systemd reads is the one graded" \
  '[ "$(_gk "$(printf "[Service]\nEnvironment=HOME=/x \\\\\nKillMode=process\n")")" = "unset" ]' \
  "read=$(_gk "$(printf '[Service]\nEnvironment=HOME=/x \\\nKillMode=process\n')") (the join makes it ONE Environment= line, which is not a KillMode directive)"
# ⛔ ANYTHING THIS READER CANNOT RESOLVE IS `opaque:` — a `%`-specifier, a quote, a path. It is never
# silently accepted, and the installer refuses it rather than claiming the unit runs as someone.
check "(u1) a '%-specifier value is opaque, never a username" \
  '[ "$(_gu "$(printf "[Service]\nUser=%%h\n")")" = "opaque:%h" ]'
# ⛔ A MALFORMED HEADER MAKES THE UNIT UNLOADABLE, SO NOTHING UNDER IT MAY BE CERTIFIED (measured with
# `systemd-analyze verify` v255: `[Service] trailing-garbage` → "Invalid section header" and the unit
# "failed to load properly", rc 1 — while `[Service]` followed only by whitespace is accepted). Before
# this rule the header expression discarded the trailing text and entered `Service` anyway, so
# `--status` graded `User=`/`KillMode=` as fine over a unit systemd will never start: an rc 0 "clean"
# over a dead dispatcher, in the very verb whose exit code is the contract.
check "(u1) a MALFORMED header ('[Service] trailing-garbage') opens NO section — the directives under it are dropped" \
  '[ "$(_gu "$(printf "[Service] trailing-garbage\nUser=cmux\n")")" = "unset" ] && [ "$(_gk "$(printf "[Service]junk\nKillMode=process\n")")" = "unset" ]' \
  "user=$(_gu "$(printf '[Service] trailing-garbage\nUser=cmux\n')") kill=$(_gk "$(printf '[Service]junk\nKillMode=process\n')")"
check "(u1) …while trailing WHITESPACE after a header is legal systemd, so that section IS entered" \
  '[ "$(_gu "$(printf "[Service]   \nUser=cmux\n")")" = "ok:cmux" ]'
# ⛔ …AND INDENTATION IS NOT AN EXEMPTION, which is the same defect one spelling over (round-2 review,
# MEASURED with `systemd-analyze verify`: two spaces or a TAB before a malformed header is still
# "Invalid section header" and the unit still fails to load, while two spaces before a WELL-FORMED header
# is accepted). systemd strips each physical line before it looks at the bracket, and the library's own
# normaliser strips indentation too — so a header test on the RAW line let the indented case through and
# the strip then made it look like a valid `[Service]`, restoring the rc 0 "clean" over a dead unit.
check "(u1) an INDENTED malformed header opens NO section either (systemd strips the line first, so indentation is not an exemption)" \
  '[ "$(_gu "$(printf "  [Service] trailing-garbage\\nUser=cmux\\n")")" = "unset" ] && [ "$(_gk "$(printf "\\t[Service]junk\\nKillMode=process\\n")")" = "unset" ]' \
  "spaces=$(_gu "$(printf '  [Service] trailing-garbage\nUser=cmux\n')") tab=$(_gk "$(printf '\t[Service]junk\nKillMode=process\n')")"
check "(u1) …while an INDENTED well-formed header still enters its section (indentation alone is legal — this arm catches an over-correction)" \
  '[ "$(_gu "$(printf "  [Service]\\nUser=cmux\\n")")" = "ok:cmux" ]'
check "(u1) …and an INLINE COMMENT after a header is not one systemd accepts, so it opens nothing (systemd.syntax(7): a comment is a line of its own)" \
  '[ "$(_gk "$(printf "  [Service]  # x\\nKillMode=process\\n")")" = "unset" ]'
# ⛔ AND THE FAULT IS REPORTED, NOT ONLY SWALLOWED (round-3 review, MEASURED). A malformed header makes
# the WHOLE unit unloadable, so a reader that only resets the section still certifies every directive
# ABOVE the bad line: a valid `[Service]` block followed by `[Service] trailing-garbage` verifies as
# "Invalid section header" (unit fails to load) while `User:`/`KillMode:` graded clean, rc 0. The
# normaliser therefore emits `!unloadable:<line>` (the same contract shape as `!unparseable:`), and the
# shipped verb turns any such line into UNKNOWN.
check "(u1) a malformed header ALSO emits '!unloadable:' from the ONE normaliser, so callers can refuse instead of grading what is above it" \
  '[ -n "$(printf "[Service]\nUser=cmux\n[Service] junk\n" | ( . "$UNITPARSE"; normalize_unit_lines ) | sed -n "s/^!unloadable://p")" ]'
# ⛔ ONE WHITESPACE CLASS, OR THE TWO SIDES DISAGREE (round-3 review, MEASURED). `[[:space:]]` in the
# normaliser's sed also stripped `\v`, `\f` and locale/multibyte spaces, which systemd does NOT strip —
# so `User<VT>=cmux` was normalised into `User=cmux` here while systemd logged "Unknown key name 'User '
# in section 'Service', ignoring" and ran as ROOT (#4450's exact defect, on a unit that LOADS, rc 0).
check "(u1) a key separated by a VERTICAL TAB is NOT a User= directive — systemd does not strip that, so it is an unknown key and the owner stays root" \
  '[ "$(_gu "$(printf "[Service]\nUser\v=cmux\n")")" = "unset" ]' \
  "read=$(_gu "$(printf '[Service]\nUser\v=cmux\n')")"
check "(u1) …and a FORM FEED before a header does not make it a header either" \
  '[ "$(_gu "$(printf "[Unit]\n\f[Service]\nUser=cmux\n")")" = "unset" ]'
# …while the whitespace systemd DOES strip still works, so the two arms above are not satisfied by
# "strips nothing": spaces and tabs around the key and the `=` are legal (systemd.syntax(7)).
check "(u1) …and spaces/tabs around the key and the '=' are still normalised" \
  '[ "$(_gu "$(printf "[Service]\n  User \t = \t cmux  \n")")" = "ok:cmux" ]'
check "(u1) a quoted value is opaque too" \
  '[ "$(_gu "$(printf "[Service]\nUser=\"cmux\"\n")")" = "opaque:\"cmux\"" ]'
# ⛔ AND THE ROOT TOKENS all have to survive to the caller, because deciding whether an `ok:` value IS
# root is the caller's job: `root` is a name, `0`/`00` are uid 0, and `12` is neither.
for _tok in root 0 00 12 cmux; do
  check "(u1) User=$_tok survives the parser as ok:$_tok (the parser resolves the VALUE, the caller decides root)" \
    '[ "$(_gu "$(printf "[Service]\nUser=%s\n" "$_tok")")" = "ok:$_tok" ]'
done

echo "== install-drainer-timer refusals =="
INSTALLER="$HERE/install-drainer-timer.sh"
if [ -f "$INSTALLER" ]; then
  T="$ROOT/inst"; mkdir -p "$T/bin" "$T/units"
  cat >"$T/bin/systemctl" <<'SC_EOF'
#!/bin/sh
case "$*" in
  *is-active*) echo active ;;
esac
exit 0
SC_EOF
  chmod +x "$T/bin/systemctl"
  out="$(PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T/units" DRAINER=/nonexistent \
        DRAINER_STATE="$T/state" bash "$INSTALLER" 2>&1)"; rc=$?
  check "installer: a missing DRAINER ABORTS instead of installing a dead unit" \
    '[ "$rc" -ne 0 ] && [ -z "$(ls -A "$T/units" 2>/dev/null)" ]' "rc=$rc units=$(ls "$T/units" | tr '\n' ' ')"
  out="$(PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T/state" DRAINER_REPO_SLUG='a|b' bash "$INSTALLER" 2>&1)"; rc=$?
  check "installer: a value that breaks the render ABORTS (no zero-byte unit, no success line)" \
    '[ "$rc" -ne 0 ] && ! grep -q "scheduled" <<<"$out"' \
    "rc=$rc · $(printf "%s" "$out" | tail -1)"
  T3="$ROOT/inst3"; mkdir -p "$T3"
  PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T3/units" DRAINER="$DRAINER" DRAINER_STATE="$T3/state" \
    DRAINER_O="$T3" bash "$INSTALLER" --dry-run >/dev/null 2>&1
  check "installer: --dry-run creates nothing (not even the state dir)" \
    '[ ! -d "$T3/state" ] && [ ! -d "$T3/units" ]'
  out="$(PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T/state" DRAINER_O="$T" bash "$INSTALLER" 2>&1)"; rc=$?
  check "installer: a good install writes BOTH units and reports the timer active" \
    '[ "$rc" -eq 0 ] && [ -s "$T/units/eldato-ai-drainer.service" ] && [ -s "$T/units/eldato-ai-drainer.timer" ] \
      && grep -q "active" <<<"$out"' "rc=$rc · $(printf "%s" "$out" | tail -1)"
  check "installer: the installed service carries an ExecStart" \
    'grep -q "^ExecStart=" "$T/units/eldato-ai-drainer.service"'
  # ⛔ THE UNIT IS AN `Environment=` PIN, SO WHATEVER IS RENDERED HERE WINS FOREVER (agent-infra#2888
  # review, P2 — verified). It used to render a retired 3000 s literal, which shadowed
  # ai-drainer.sh's own `${LANE_TIMEOUT:-${LANE_BACKSTOP_S:-7200}}` on every installed box: drainer lanes
  # stayed capped at 50 min (300 s above the 2700 s progress allowance) and raising the seam changed
  # nothing there — the censoring surviving on the box whose job is to drain the backlog. Rendered with the
  # harness's two lane-bound variables scrubbed so this measures the SEAM, not whatever the ambient env
  # happens to carry.
  #
  # ⛔ BOTH, NOT JUST `LANE_TIMEOUT` (agent-infra#4034 review, P2 — reproduced). The installer resolves its
  # default as `${LANE_TIMEOUT:-$DRAINER_LANE_TIMEOUT}` and then `DRAINER_LANE_TIMEOUT="${LANE_BACKSTOP_S:-}"`
  # (install-drainer-timer.sh:136,160,199), so `LANE_BACKSTOP_S` is a SECOND ambient way into the rendered
  # pin and into `--status`'s `want`. Scrubbing only `LANE_TIMEOUT` therefore left every arm below reading
  # the CALLER's environment: measured on a box whose controller exports `LANE_BACKSTOP_S=7200`,
  # `bash ai-drainer.test.sh` reported **194 passed, 3 failed** with nothing set on the command line — the
  # "installed pin == seam" arm and BOTH `--status` arms (the clean one reds, and the deliberate 7200 pin
  # compares equal so it reads CLEAN). That inverts the suite on exactly the stale-pin cell this change
  # exists to make visible, and a fixer would then "fix" the test instead of reading the pin. Set
  # `LANE_TIMEOUT=7200 LANE_BACKSTOP_S=7200 bash …` and this must stay green: the arms measure the SEAM.
  T4="$ROOT/inst4"; mkdir -p "$T4"
  SEAM_T="$(sed -n 's/^LANE_BACKSTOP_S="${LANE_BACKSTOP_S:-\([0-9][0-9]*\)}".*/\1/p' "$HERE/spawn-gate.sh" | head -1)"
  ( unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
      DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" >/dev/null 2>&1 )
  check "installer: the installed unit pins LANE_TIMEOUT to the SEAM (${SEAM_T:-?}s), not a retired 3000s literal" \
    'v="$(sed -n "s/^Environment=LANE_TIMEOUT=//p" "$T4/units/eldato-ai-drainer.service" 2>/dev/null)"; [ -n "$SEAM_T" ] && [ "$v" = "$SEAM_T" ]' \
    "rendered='$(sed -n 's/^Environment=LANE_TIMEOUT=//p' "$T4/units/eldato-ai-drainer.service" 2>/dev/null)' seam='${SEAM_T:-}'"
  # ⛔ THE PIN IT JUST WROTE IS ONLY VISIBLE IF SOMETHING READS IT BACK (agent-infra#4034 review). The unit
  # is rendered at INSTALL time, so a cell installed before the seam moved carries the OLD value and keeps
  # dispatching at the old cap — and `--status` used to report only installed/MISSING + timer state, so
  # such a box read healthy. These arms grade the reading: matching pin → clean (0), stale pin → warned
  # AND 3 (a warning only an eye can read is the invisibility this fixes), no pin on disk → graded
  # against the unit's OWN `ExecStart` script rather than silently compared against an empty string, a
  # cap that cannot be determined → UNKNOWN **and 5**, and nothing installed at all → 4.
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status prints the INSTALLED LANE_TIMEOUT pin beside what it would render, and is clean when they agree" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  cp "$T4/units/eldato-ai-drainer.service" "$T4/svc.bak"
  # grep -v + printf, not `sed -i`: regenerating a fixture, and the repo's editing rules keep `sed` out of
  # line surgery. This is a unit installed BEFORE the seam moved, which is the exact artifact in the wild.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=7200\n' >>"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status WARNS and exits 3 on a STALE pin (a pre-change unit still dispatching at 7200)" \
    '[ "$rc" -eq 3 ] && grep -q STALE <<<"$out" && grep -q "7200 s" <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"

  # ⛔ THE PIN IS RECOGNISED IN EVERY FORM systemd ACCEPTS, NOT IN ONE LINE SHAPE (re-review of #4065,
  # finding 1 — the fail-open this block removes). The reader was `grep '^Environment=LANE_TIMEOUT='`,
  # which is a SPELLING match: a quoted pin and a multi-assignment line are both LEGAL systemd
  # (systemd.exec(5) `Environment=`), both read as "the unit carries no pin", and `--status` then graded
  # the `ExecStart=` script instead and exited 0 — published as "provably agrees with the seam" — over a
  # box dispatching at 7200 s. A drop-in under `<unit>.service.d/*.conf` is parsed AFTER the unit, so it
  # WINS; reading only the base file certified a value systemd had already overridden. Every arm below
  # was rc 0 before this change (verified on this fixture) and is 3 now.
  for _form in '"LANE_TIMEOUT=7200"' 'HOME=/tmp/x LANE_TIMEOUT=7200' 'LANE_TIMEOUT=7200'; do
    grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
    case "$_form" in
      *' '*) printf 'Environment=%s\n' "$_form" >>"$T4/units/eldato-ai-drainer.service" ;;   # list form
      *)     printf '  Environment = %s\n' "$_form" >>"$T4/units/eldato-ai-drainer.service" ;; # indented + spaces around `=`
    esac
    out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
          DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
    check "installer: --status READS the pin written as 'Environment=${_form}' (a legal systemd spelling, not an ABSENT pin)" \
      '[ "$rc" -eq 3 ] && grep -q STALE <<<"$out" && grep -q "7200 s installed" <<<"$out" && ! grep -q "carries no pin" <<<"$out"' \
      "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  done
  # ...and the DROP-IN both ways, because it is the case where reading the base file alone gives a
  # CONFIDENT WRONG answer rather than merely a missing one: stale base + fresh drop-in must read CLEAN,
  # fresh base + stale drop-in must read STALE.
  # ⛔ EVERY FIXTURE BELOW CARRIES ITS `[Service]` HEADER, and after the round-2 F2 finding that is
  # LOAD-BEARING, not decoration: `Environment=`/`ExecStart=` are honoured only in `[Service]`
  # (systemd.exec(5): "The execution specific configuration options are configured in the `[Service]`,
  # `[Socket]`, `[Mount]`, or `[Swap]` sections"), so a headerless fixture is a unit whose directives
  # systemd IGNORES — it would measure the parser against an artifact the installer can never write, and
  # that is exactly the section-blindness the arms at the end of this block now pin in both directions.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=%s\n' "${SEAM_T:?}" >>"$T4/units/eldato-ai-drainer.service"
  mkdir -p "$T4/units/eldato-ai-drainer.service.d"
  printf '[Service]\nEnvironment=LANE_TIMEOUT=7200\n' >"$T4/units/eldato-ai-drainer.service.d/override.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status reads a DROP-IN's pin, which systemd applies AFTER the unit and therefore WINS" \
    '[ "$rc" -eq 3 ] && grep -q "7200 s installed" <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=7200\n' >>"$T4/units/eldato-ai-drainer.service"
  printf '[Service]\nEnvironment="LANE_TIMEOUT=%s"\n' "${SEAM_T:?}" >"$T4/units/eldato-ai-drainer.service.d/override.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: …and the drop-in wins in the OTHER direction too — a stale base overridden back to the seam reads CLEAN" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  rm -rf "$T4/units/eldato-ai-drainer.service.d"
  # ⛔ AND A DROP-IN SYSTEMD DROPS CANNOT MOVE THE PIN, IN EITHER DIRECTION (round-3 verification of the
  # round-2 fix, F5 — MEASURED rc 0). `Environment=` is a `[Service]` directive, and a drop-in whose first
  # line IS a directive (no `[Service]` header) has that line belong to NO section: systemd's own parser
  # (`v257 src/shared/conf-parser.c:253`) logs "Assignment outside of section. Ignoring." and DROPS it. The
  # reader used to `cat` the unit and then its drop-ins into ONE text, so such a line was attached to
  # whatever section the unit file ended in — the drop-in the manager ignores was graded as the effective
  # pin. On a stale base that is the exact false PASS this round removes: "pin: 36000 s installed ·
  # agrees", **rc 0**, over a box at 7200.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=7200\n' >>"$T4/units/eldato-ai-drainer.service"
  mkdir -p "$T4/units/eldato-ai-drainer.service.d"
  printf 'Environment=LANE_TIMEOUT=%s\n' "${SEAM_T:?}" >"$T4/units/eldato-ai-drainer.service.d/headerless.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: a HEADERLESS drop-in is a file systemd DROPS, so its pin cannot rescue a stale base — the unit's 7200 still grades STALE (pre-fix: rc 0 'agrees')" \
    '[ "$rc" -eq 3 ] && grep -q "7200 s installed" <<<"$out" && grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ...and the mirror, so the arm is not just "a stray file always reds": a headerless drop-in naming a
  # STALE cap over a base that pins the seam is equally ignored, so that box IS at the seam and reads CLEAN.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=%s\n' "${SEAM_T:?}" >>"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=7200\n' >"$T4/units/eldato-ai-drainer.service.d/headerless.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: …and a headerless drop-in cannot make a seam-pinned unit read STALE either — it is dropped, so the pin grades CLEAN (pre-fix: false STALE, rc 3)" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  rm -rf "$T4/units/eldato-ai-drainer.service.d"
  # ⛔ A BARE `Environment=` RESET CLEARS AN EARLIER PIN (systemd.exec(5)), and the shipped template carries
  # the name `LANE_TIMEOUT` in a COMMENT — so "some line mentions it" is NOT the test for UNKNOWN. This arm
  # is what keeps the UNKNOWN arm below from being a text grep that reds a well-formed unit.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=7200\nEnvironment=\n' >>"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: a BARE 'Environment=' reset CLEARS the pin — it reads as no-pin (ExecStart grading), not as a stale 7200" \
    'grep -q "carries no pin" <<<"$out" && ! grep -q STALE <<<"$out" && ! grep -q "7200 s installed" <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ⛔ AND A PIN NOTHING COULD RESOLVE IS ITS OWN STATE: UNKNOWN (5), NEVER ABSENCE (re-review of #4065,
  # finding 1's second half). An unterminated quote makes systemd return EINVAL and ABANDON the whole
  # line, so the cap this box dispatches at is UNKNOWABLE from the unit — reporting it as "the unit
  # carries no pin" is the false clean this exit code exists to remove, one spelling over.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment="LANE_TIMEOUT=7200\n' >>"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status NAMES an unparseable pin line and exits 5, never reporting it as an ABSENT pin" \
    '[ "$rc" -eq 5 ] && grep -q "UNREADABLE PIN" <<<"$out" && ! grep -q "carries no pin" <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ...and a pin whose VALUE is not a number of seconds is the same class: a cap that cannot be compared is
  # not a stale cap (not 3) and certainly not a fresh one (never 0).
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=abc\n' >>"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status NAMES a non-numeric pin and exits 5 (a cap that cannot be compared is UNKNOWN, not STALE and not clean)" \
    '[ "$rc" -eq 5 ] && grep -q "UNREADABLE PIN" <<<"$out" && grep -q "abc" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/true\n' >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  # ⛔ AND "UNKNOWN" IS NOT "CLEAN" EITHER (agent-infra#4034 review, P3). Once the exit code is the
  # contract, a named-but-zero exit is still a false PASS to an automated check: the unit is installed
  # but the cap it dispatches at cannot be read, so the correct answer is "not verifiably armed".
  check "installer: --status names an ABSENT pin as absent AND exits 5 when the cap cannot be determined (never 0 = 'clean')" \
    '[ "$rc" -eq 5 ] && grep -q "carries no pin" <<<"$out" && grep -q UNKNOWN <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  # ⛔ "NO PIN" IS NOT "CLEAN" BY DEFAULT (agent-infra#4034 review, P3). A unit with no pin dispatches at
  # the default COMPILED INTO THE ai-drainer.sh ITS OWN `ExecStart=` NAMES — so on a box whose `$O` tree
  # predates this seam the box keeps the OLD cap while the checkout, the docs and the suite all say the
  # new one, which is the very state exit 3 exists to make automatable. Read the script the unit would
  # actually run (never the copy this checkout happens to have), and grade it: matching → clean, stale →
  # warned AND 3, unreadable → named as UNKNOWN **and 5** (not 0: once the exit code is the contract, a
  # named-but-zero exit is still a false PASS to an automated check).
  cp "$HERE/ai-drainer.sh" "$T4/drainer-fresh.sh"
  # One ExecStart and no pin: the shape a real no-pin unit has. (Appending to `svc.bak` would leave TWO
  # ExecStart lines, which systemd rejects for a Type=simple unit — a fixture should look like the
  # artifact it stands for, not like something the installer could never have written.)
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status grades an ABSENT pin against the unit's OWN ExecStart script, and is clean when they agree" \
    '[ "$rc" -eq 0 ] && grep -q "carries no pin" <<<"$out" && grep -q "agrees" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  # A one-line stand-in for the `$O` copy a pre-#4034 box still has: the reader below parses exactly this
  # line, so the fixture carries the shape and not a paraphrase of it.
  printf 'LANE_TIMEOUT="${LANE_TIMEOUT:-${LANE_BACKSTOP_S:-7200}}"\n' >"$T4/drainer-stale.sh"
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-stale.sh" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status WARNS and exits 3 when a NO-PIN unit's ExecStart script still carries the OLD compiled default" \
    '[ "$rc" -eq 3 ] && grep -q STALE <<<"$out" && grep -q "7200 s" <<<"$out" && grep -q "carries no pin" <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  # ⛔ THE NO-PIN ARM READS `ExecStart=` FROM THE UNIT **+ ITS DROP-INS** (round-2 re-review, P2 — verified).
  # It read the BASE file alone with a `^ExecStart=/bin/bash ` spelling match, while the `Environment=`
  # reader two arms above already used the drop-in-aware `$unit_text`. systemd.unit(5): a `<unit>.d/*.conf`
  # is "parsed after the main unit file itself has been parsed", and systemd.service(5) makes a bare
  # `ExecStart=` a RESET — so a drop-in that masks the command is what systemd RUNS. The arm graded the
  # base file's script instead, printed "agrees with the … s this checkout would render" and returned 0.
  # MEASURED pre-fix on the fixture below: **rc 0** (the false clean this block removes); post-fix rc 3.
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh" >"$T4/units/eldato-ai-drainer.service"
  mkdir -p "$T4/units/eldato-ai-drainer.service.d"
  printf '[Service]\nExecStart=\nExecStart=/bin/bash %s\n' "$T4/drainer-stale.sh" \
    >"$T4/units/eldato-ai-drainer.service.d/mask.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status grades the ExecStart a DROP-IN actually installs, not the base file's (pre-fix: rc 0 'agrees')" \
    '[ "$rc" -eq 3 ] && grep -q STALE <<<"$out" && grep -q "drainer-stale.sh" <<<"$out" && ! grep -q "agrees" <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  # ...and in the OTHER direction, so the arm is not simply 'a drop-in always reds': a drop-in that
  # overrides a stale base back to the seam is what systemd runs, and that box IS at the seam.
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-stale.sh" >"$T4/units/eldato-ai-drainer.service"
  printf '[Service]\nExecStart=\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh" \
    >"$T4/units/eldato-ai-drainer.service.d/mask.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: …and a drop-in that overrides a STALE base back to the seam reads CLEAN (the graded script is the one systemd runs)" \
    '[ "$rc" -eq 0 ] && grep -q "agrees" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  rm -rf "$T4/units/eldato-ai-drainer.service.d"
  # ⛔ AND THE SPELLING: systemd accepts whitespace around the `=` (systemd.exec(5)/systemd.unit(5) key
  # syntax), so `ExecStart = /bin/bash <script>` is the SAME directive. The old reader matched only the
  # literal `^ExecStart=/bin/bash `, so this legal unit read as "names no readable script" — UNKNOWN (5)
  # — instead of being graded at all (measured pre-fix: rc 5, post-fix rc 3).
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart = /bin/bash %s\n' "$T4/drainer-stale.sh" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status READS 'ExecStart = /bin/bash <script>' (whitespace around the '=' is legal systemd) and grades it" \
    '[ "$rc" -eq 3 ] && grep -q STALE <<<"$out" && grep -q "7200 s" <<<"$out"' \
    "rc=$rc · $(grep 'pin:' <<<"$out" | head -1)"
  # ⛔ A DIRECTIVE THAT MOVES THE ENVIRONMENT BEHIND `Environment=` IS NOT A CERTIFIED PIN (round-2
  # re-review, F1/F3 — every arm below was MEASURED at rc 0 before this change). The pin reader compiles
  # `Environment=` and nothing else, while systemd builds the environment from SEVERAL sources and
  # `systemd.exec(5)` makes the LATER one win: `Environment=`, then `EnvironmentFile=`, then
  # `PassEnvironment=`, with `UnsetEnvironment=` applied "as the final step". A C-style escape or a
  # `%`-specifier (`systemd.syntax(7)` Table 1; `\x4C` is `L`) rewrites a NAME, not just a value, so it
  # can spell `LANE_TIMEOUT` on a line this text spells differently. In all of those the cap is
  # UNKNOWABLE from the unit, so the honest verdict is UNKNOWN (5) NAMING the construct — never
  # "36000 s installed … agrees" (rc 0) over a box dispatching at 7200.
  #
  # `EnvironmentFile=` is the shape an operator reaches for first, and the drop-in directory it is written
  # in is the very one this reader now scans.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=%s\n' "${SEAM_T:?}" >>"$T4/units/eldato-ai-drainer.service"
  printf 'LANE_TIMEOUT=7200\n' >"$T4/lane.env"
  mkdir -p "$T4/units/eldato-ai-drainer.service.d"
  printf '[Service]\nEnvironmentFile=%s\n' "$T4/lane.env" >"$T4/units/eldato-ai-drainer.service.d/envfile.conf"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status REFUSES (5) when a drop-in sets the cap via EnvironmentFile=, which systemd applies OVER Environment= (pre-fix: rc 0 'agrees')" \
    '[ "$rc" -eq 5 ] && grep -q "UNREADABLE CAP" <<<"$out" && grep -q "EnvironmentFile=" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -iE 'UNREADABLE|pin:' <<<"$out" | head -1)"
  # ...and the SAME directive under a header systemd IGNORES is NOT a reason to refuse: an `[Install]`
  # `EnvironmentFile=` does nothing, and refusing on it would be the section-blindness F2 is about, in
  # the other direction (a false block on a unit that is exactly right).
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=%s\n[Install]\nEnvironmentFile=%s\nWantedBy=timers.target\n' \
    "$T4/drainer-fresh.sh" "${SEAM_T:?}" "$T4/lane.env" >"$T4/units/eldato-ai-drainer.service"
  rm -rf "$T4/units/eldato-ai-drainer.service.d"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: an EnvironmentFile= under [Install] is a directive systemd IGNORES, so --status stays CLEAN (refusing would be a false block)" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q "UNREADABLE CAP" <<<"$out"' \
    "rc=$rc · $(grep -iE 'UNREADABLE|pin:' <<<"$out" | head -1)"
  # ⛔ A PIN systemd IGNORES IS NOT A PIN (round-2 re-review, F2). `Environment=` is honoured in
  # `[Service]` only (systemd.exec(5), quoted at the fixture header above), so this unit dispatches at
  # the 7200 compiled into its `[Service]` script while the section-blind reader certified the `[Install]`
  # pin at 36000 and exited 0. The section-aware reader grades the SCRIPT and exits 3.
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\n[Install]\nEnvironment=LANE_TIMEOUT=%s\nWantedBy=timers.target\n' \
    "$T4/drainer-stale.sh" "${SEAM_T:?}" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status does NOT read a pin from [Install] — it grades the [Service] script's 7200 and exits 3 (pre-fix: rc 0 'clean')" \
    '[ "$rc" -eq 3 ] && grep -q "carries no pin" <<<"$out" && grep -q "7200 s" <<<"$out" && ! grep -q "s installed" <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ...and the mirror, which red in the OTHER direction: a stale `Environment=` left in `[Unit]` behind a
  # correct `[Service]` pin is a directive systemd does not read, so the box IS at the seam. The
  # section-blind reader called it STALE (rc 3) and would have sent an operator to re-render a right unit.
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=%s\n[Unit]\nEnvironment=LANE_TIMEOUT=7200\n' \
    "$T4/drainer-fresh.sh" "${SEAM_T:?}" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: …and a stale Environment= left in [Unit] is NOT read — the [Service] pin grades CLEAN (pre-fix: false STALE, rc 3)" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ⛔ A BACKSLASH CONTINUATION IS ONE DIRECTIVE, NOT TWO LINES (round-2 re-review, F3 — MEASURED at rc 0
  # before this change). systemd.syntax(7): "Lines ending in a backslash are concatenated with the
  # following line while reading and the backslash is replaced by a space character", so the SECOND
  # assignment on the joined directive wins and systemd hands the process 7200 — while a physical-line
  # reader saw `HOME=/x` alone and reported "carries no pin … agrees" (rc 0). Read through the join, the
  # pin is 7200 and the box is named STALE (3).
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=HOME=/x \\\nLANE_TIMEOUT=7200\n' \
    "$T4/drainer-fresh.sh" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status READS a pin written after a backslash CONTINUATION and exits 3 (pre-fix: rc 0 'carries no pin … agrees')" \
    '[ "$rc" -eq 3 ] && grep -q "7200 s installed" <<<"$out" && grep -q STALE <<<"$out" && ! grep -q "carries no pin" <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ⛔ AND A C-STYLE ESCAPE SPELLS THE NAME (round-2 re-review, F3b — MEASURED at rc 0 before this change).
  # systemd.syntax(7) Table 1: `\x4C` is `L` and `\x4E` is `N`, so `Environment=\x4CA\x4EE_TIMEOUT=7200` is
  # a 7200 pin to the manager and an unknown variable to every reader here. A name this text cannot spell
  # is not "no pin": it is UNKNOWN (5), naming the line.
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=\\x4CA\\x4EE_TIMEOUT=7200\nEnvironment=LANE_TIMEOUT=%s\n' \
    "$T4/drainer-fresh.sh" "${SEAM_T:?}" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status REFUSES (5) on a C-style escape that can spell LANE_TIMEOUT (pre-fix: rc 0 '36000 s installed')" \
    '[ "$rc" -eq 5 ] && grep -q "UNREADABLE CAP" <<<"$out" && grep -qF 'x4CA' <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -iE 'UNREADABLE|pin:' <<<"$out" | head -1)"
  # ...and a `%`-SPECIFIER is the same class: systemd expands `%h` to the manager user's home in
  # `Environment=` values and in the `ExecStart=` command line, so the value this reader sees is not the
  # value the service gets. (% is doubled here only because printf reads it as a format character.)
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=%s\nEnvironment=HOME=%%h\n' \
    "$T4/drainer-fresh.sh" "${SEAM_T:?}" >"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status REFUSES (5) on a '%'-specifier, which systemd expands in Environment= (pre-fix: rc 0 'agrees')" \
    '[ "$rc" -eq 5 ] && grep -q "UNREADABLE CAP" <<<"$out" && grep -qF "HOME=%h" <<<"$out"' \
    "rc=$rc · $(grep -iE 'UNREADABLE|pin:' <<<"$out" | head -1)"
  # ⛔ AND THE CONTROLS THAT KEEP THOSE ARMS HONEST: an ESCAPED QUOTE inside a quoted value is legal
  # systemd AND read correctly here (the disk reaper's read-back has the same arm, and refusing it would
  # be a false block with an untrue reason), so it must stay CLEAN rather than trip the hazard list.
  grep -v '^Environment=LANE_TIMEOUT=' "$T4/svc.bak" >"$T4/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=%s\nEnvironment="HOME=%s/h\\"ome"\n' "${SEAM_T:?}" "$T4" >>"$T4/units/eldato-ai-drainer.service"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: an escaped quote in a quoted value is NOT a hazard — the pin still grades CLEAN (no false block)" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q "UNREADABLE CAP" <<<"$out"' \
    "rc=$rc · $(grep -iE 'UNREADABLE|pin:' <<<"$out" | head -1)"
  # ⛔ AND A BOX WITH NO UNIT AT ALL IS NOT HEALTHY (agent-infra#4034 review, P3 — verified). The whole
  # grading block is inside `if [ -f "$UNIT_DIR/$svc" ]`, so an empty unit dir printed `… MISSING` and
  # exited 0 — indistinguishable, to an automated check reading the published contract, from "the drainer
  # is armed at the right cap". Verified pre-fix: rc 0 on this exact fixture.
  mkdir -p "$T4/none"
  out="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$T4/none" DRAINER="$DRAINER" \
        DRAINER_STATE="$T4/state" DRAINER_O="$T4" bash "$INSTALLER" --status 2>&1)"; rc=$?
  check "installer: --status exits 4 (not 0) when NOTHING is installed — 'no drainer at all' must not read healthy" \
    '[ "$rc" -eq 4 ] && grep -q MISSING <<<"$out" && grep -q "NOT ARMED" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep 'MISSING\|NOT ARMED' <<<"$out" | head -1)"
  # ⛔ THE UNIT IS READ FROM THE SOURCE THAT IS TRUTHFUL FOR THE TARGET, NOT FROM `$UNIT_DIR` ALONE
  # (round-2 re-review, P3 — left open by the round-3 lane, closed here). `$UNIT_DIR/<unit>.d/*.conf` is
  # ONE directory in a PRIORITY-ORDERED list: systemd also merges `/run/systemd/system/<unit>.d` and
  # `/usr/lib/systemd/system/<unit>.d` (systemd.unit(5): drop-ins are read "from `<unit>.d/` directories
  # in all the directories searched for unit files"), and a user unit adds the higher-priority user dirs.
  # A drop-in in any of those was INVISIBLE here, so `--status` certified a cap the box does not dispatch
  # at — the same false PASS this block is about, one directory over. The fix is the resolver the disk
  # reaper already used (`systemctl cat`), now ONE definition in the shared lib (`unit_text_effective`).
  # The fixture takes the USER target, because that is the one this suite can build without root: a
  # private HOME (the install dir), `SUDO=false` so the system arm is not chosen, and a fake `systemctl`
  # that answers `--user show-environment` and `--user cat`. The file on disk pins the SEAM; the manager's
  # merged view carries a 7200 drop-in from `/run/systemd/system/…d`, which no file read can see.
  TM="$ROOT/instmgr"; mkdir -p "$TM/home/.config/systemd/user" "$TM/bin"
  printf '#!/bin/bash\nLANE_TIMEOUT="${LANE_TIMEOUT:-${LANE_BACKSTOP_S:-36000}}"\n' >"$TM/fresh.sh"
  printf '[Service]\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=%s\n' \
    "$TM/fresh.sh" "${SEAM_T:?}" >"$TM/home/.config/systemd/user/eldato-ai-drainer.service"
  printf '[Timer]\nOnUnitActiveSec=20min\n' >"$TM/home/.config/systemd/user/eldato-ai-drainer.timer"
  printf '#!/bin/sh\ncase "$*" in\n  *show-environment*) echo HOME=/x ;;\n  *"cat eldato-ai-drainer.service"*) [ -f "%s/cat.txt" ] && cat "%s/cat.txt" ;;\n  *is-active*) echo active ;;\nesac\nexit 0\n' \
    "$TM" "$TM" >"$TM/bin/systemctl"
  chmod +x "$TM/bin/systemctl"
  status_mgr() { ( unset LANE_TIMEOUT LANE_BACKSTOP_S SYSTEMD_UNIT_DIR; HOME="$TM/home" \
      PATH="$TM/bin:$PATH" SUDO=false DRAINER="$TM/fresh.sh" DRAINER_STATE="$TM/state" \
      DRAINER_O="$TM" bash "$INSTALLER" --status 2>&1 ); }
  # The manager's answer: the installed pin, then a drop-in from the SYSTEM priority dir that systemd
  # merges and this checkout cannot open. `# /path` separators mark each file, as `systemctl cat` emits.
  printf '# /etc/systemd/system/eldato-ai-drainer.service\n[Service]\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=%s\n# /run/systemd/system/eldato-ai-drainer.service.d/50-cap.conf\n[Service]\nEnvironment=LANE_TIMEOUT=7200\n' \
    "$TM/fresh.sh" "${SEAM_T:?}" >"$TM/cat.txt"
  out="$(status_mgr)"; rc=$?
  check "installer: --status grades the unit the MANAGER reports, so a drop-in in /run/systemd/system (invisible to a \$UNIT_DIR read) cannot be certified away — rc 3 (pre-fix: rc 0 'clean')" \
    '[ "$rc" -eq 3 ] && grep -q "7200 s installed" <<<"$out" && grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # …and the mirror: a manager that merges a FRESH override over a stale installed file is a box AT the
  # seam, so grading the file instead would send an operator to re-render a right unit (the false-block
  # direction of the same blindness).
  printf 'LANE_TIMEOUT="${LANE_TIMEOUT:-${LANE_BACKSTOP_S:-7200}}"\n' >"$TM/stale.sh"
  printf '[Service]\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=7200\n' "$TM/stale.sh" \
    >"$TM/home/.config/systemd/user/eldato-ai-drainer.service"
  printf '# /etc/systemd/system/eldato-ai-drainer.service\n[Service]\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=7200\n# /run/systemd/system/eldato-ai-drainer.service.d/50-cap.conf\n[Service]\nEnvironment=LANE_TIMEOUT=%s\n' \
    "$TM/stale.sh" "${SEAM_T:?}" >"$TM/cat.txt"
  out="$(status_mgr)"; rc=$?
  check "installer: …and the manager's merge wins in the OTHER direction too — a fresh override over a stale install reads CLEAN (pre-fix: false STALE, rc 3)" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # …and a manager that CANNOT answer for a user unit is not a reason to red a good box: the user config
  # dir IS the dir it failed to list, so the file read is still truthful there (fail-closed stays for the
  # SYSTEM target, where an unreadable merge is indistinguishable from an empty one — the lib arm below).
  : >"$TM/cat.txt"
  printf '[Service]\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=%s\n' \
    "$TM/fresh.sh" "${SEAM_T:?}" >"$TM/home/.config/systemd/user/eldato-ai-drainer.service"
  out="$(status_mgr)"; rc=$?
  check "installer: a manager with no answer for a USER unit falls back to the installed file and stays CLEAN (no false block)" \
    '[ "$rc" -eq 0 ] && grep -q "pin: ${SEAM_T:-______} s installed" <<<"$out" && ! grep -q STALE <<<"$out"' \
    "rc=$rc · $(grep -i 'pin:' <<<"$out" | head -1)"
  # ⛔ AND FOR THE SYSTEM TARGET AN UNREADABLE MERGE IS rc 1 — which `--status` maps to UNKNOWN (5), never
  # to a clean grade. Only systemd knows `/run/systemd/system/*.d` and `/usr/lib/systemd/system/*.d`, so
  # "systemctl cat printed nothing" cannot be told apart from "there is no drop-in": the resolver refuses
  # instead of guessing, exactly as the disk reaper's read-back does.
  librc="$( . "$HERE/../lib/systemd-unit-parse.sh"; unit_text_effective /bin/false system /nonexistent u.service >/dev/null 2>&1; echo $? )"
  check "installer: the shared resolver REFUSES (rc 1) when a SYSTEM unit's merge cannot be read — an unreadable answer is never 'no drop-in'" \
    '[ "$librc" = 1 ]' "rc=$librc"
  libout="$( . "$HERE/../lib/systemd-unit-parse.sh"; unit_text_effective /bin/false override "$T4/units" eldato-ai-drainer.service 2>/dev/null )"
  check "installer: …while the documented override target still resolves from the files (positive control, so the refusal above is not simply 'always rc 1')" \
    'grep -q "^ExecStart=" <<<"$libout"' "units text: $(printf '%s' "$libout" | head -2 | tr '\n' ' ')"
  # ── (i1) THE RENDER IS GRADED FOR THE TWO DIRECTIVES THAT DECIDE WHETHER THE DISPATCHER IS SAFE ──
  # ⛔ agent-infra#4454 + #4450. The installer used to write whatever the template rendered: a unit with
  # no `KillMode=` (systemd tears down every lane the oneshot backgrounded) or with `User=root` (every
  # lane leaves a root-owned worktree in a non-root state dir) installed and printed "scheduled". The
  # arms below drive the SHIPPED `render()` through `--dry-run`, so what is graded is the artifact the
  # install would have written.
  TPL="$HERE/../../templates/systemd"
  badtpl() { # badtpl <dir> <sed-expr-on-the-service-template>
    mkdir -p "$1"
    cp "$TPL/eldato-ai-drainer.timer" "$1/"
    sed "$2" "$TPL/eldato-ai-drainer.service" >"$1/eldato-ai-drainer.service"
  }
  TI="$ROOT/inst-gate"; mkdir -p "$TI/o"
  dry() { # dry <templates-dir> [extra env...] → sets RC / OUTI
    OUTI="$(env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TI/units" TEMPLATES_DIR="$1" DRAINER="$DRAINER" \
        DRAINER_STATE="$TI/state" DRAINER_O="$TI/o" bash "$INSTALLER" --dry-run 2>&1)"; RC=$?
  }
  badtpl "$TI/nokill" '/^KillMode=/d'
  dry "$TI/nokill"
  check "(i1) render REFUSES a service with no KillMode=process (the #4454 tick would have every lane SIGTERMed)" \
    '[ "$RC" -ne 0 ] && grep -q "KillMode=process" <<<"$OUTI" && [ ! -s "$TI/units/eldato-ai-drainer.service" ]' \
    "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  badtpl "$TI/wrongkill" 's/^KillMode=process$/KillMode=control-group/'
  dry "$TI/wrongkill"
  check "(i1) …and refuses any OTHER KillMode, not just the absent one" \
    '[ "$RC" -ne 0 ] && grep -q "control-group" <<<"$OUTI"' "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  # `User=0` is uid 0 in systemd's own grammar (systemd.exec(5) accepts a name OR a uid), so a template
  # that spells root as a digit must be refused exactly like `User=root`.
  for _u in root 0 00; do
    badtpl "$TI/root$_u" "s/^User={{USER}}$/User=$_u/"
    dry "$TI/root$_u"
    check "(i1) render REFUSES User=$_u on a non-user target (every lane would leave a root-owned worktree, #4450)" \
      '[ "$RC" -ne 0 ] && grep -qi "USER" <<<"$OUTI" && grep -q "REFUSING\|refusing" <<<"$OUTI"' \
      "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  done
  badtpl "$TI/nouser" '/^User=/d'
  dry "$TI/nouser"
  check "(i1) …and REFUSES a template with NO User= at all — systemd.exec(5) resolves an absent owner to ROOT" \
    '[ "$RC" -ne 0 ] && grep -qi "NO usable User=" <<<"$OUTI"' "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  # ⛔ A TEMPLATE WHOSE HEADER SYSTEMD REJECTS IS REFUSED AT RENDER TIME (round-3 review): the whole unit
  # fails to load, so there is no such thing as "mostly installable".
  badtpl "$TI/badhdr" 's/^\[Service\]$/[Service] trailing-garbage/'
  dry "$TI/badhdr"
  check "(i1) render REFUSES a template whose [Service] header systemd rejects (the whole unit would fail to load)" \
    '[ "$RC" -ne 0 ] && grep -q "UNLOADABLE\|Invalid section header" <<<"$OUTI"' \
    "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  # ⛔ AND THE POSITIVE CONTROL, so the four arms above cannot be satisfied by "this verb always refuses":
  # the SHIPPED template still installs.
  dry "$TPL"
  check "(i1) …while the shipped template still renders cleanly (the refusals above are not 'always refuses')" \
    '[ "$RC" -eq 0 ] && grep -q "KillMode=process" <<<"$OUTI"' "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"

  # ── (i2) `TARGET=system` ROUTES EVERY PRIVILEGED MUTATION THROUGH `$SUDO` ─────────────────────────
  # ⛔ agent-infra#4450: `mkdir -p`, `cp` and `rm -f` ran unescalated, so a cell's real install died with
  # `Permission denied` and the documented workaround became `sudo bash install-drainer-timer.sh` — which
  # is how the root-owned units got written in the first place. `$SUDO` is therefore a seam here: a
  # logger that records every command it is asked to escalate, and then runs it.
  TSYS="$TI/sysunits"; TSB="$TI/sysbin"; mkdir -p "$TSYS" "$TSB"
  cat >"$TSB/systemctl" <<SC_EOF
#!/bin/sh
case "\$*" in
  *show-environment*) echo HOME=/root ;;
  *"cat eldato-ai-drainer.service"*) [ -f "$TSYS/eldato-ai-drainer.service" ] && cat "$TSYS/eldato-ai-drainer.service" ;;
  *is-active*) echo active ;;
esac
exit 0
SC_EOF
  chmod +x "$TSB/systemctl"
  cat >"$TI/sudolog" <<'SL_EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$SUDO_LOG"
exec "$@"
SL_EOF
  chmod +x "$TI/sudolog"
  : >"$TI/sudo.log"
  sysrun() { # sysrun <installer args...> → sets RC / OUTI
    OUTI="$(unset SYSTEMD_UNIT_DIR; env PATH="$TSB:$PATH" SUDO="$TI/sudolog" SUDO_LOG="$TI/sudo.log" \
        SYSTEM_UNIT_DIR="$TSYS" TEMPLATES_DIR="$TPL" DRAINER="$DRAINER" DRAINER_STATE="$TI/state-sys" \
        DRAINER_O="$TI/o" bash "$INSTALLER" "$@" 2>&1)"; RC=$?
  }
  [ -d "$TI/state-sys" ] || mkdir -p "$TI/state-sys"
  sysrun
  check "(i2) a TARGET=system install writes the units and escalates BOTH the mkdir and the write" \
    '[ "$RC" -eq 0 ] && [ -s "$TSYS/eldato-ai-drainer.service" ] && grep -qE "mkdir -p .*$TSYS" "$TI/sudo.log" && grep -q "install -m 0644" "$TI/sudo.log"' \
    "rc=$RC · sudo=$(tr '\n' '|' <"$TI/sudo.log")"
  check "(i2) …and it does NOT escalate a plain cp (the privileged write states its own mode)" \
    '! grep -qE "^cp " "$TI/sudo.log"' "sudo=$(tr '\n' '|' <"$TI/sudo.log")"
  sysrun --uninstall
  check "(i2) --uninstall escalates its rm and verifies BOTH the timer AND the service are gone" \
    '[ "$RC" -eq 0 ] && [ ! -f "$TSYS/eldato-ai-drainer.timer" ] && [ ! -f "$TSYS/eldato-ai-drainer.service" ] && grep -q "rm -f .*eldato-ai-drainer.timer.*eldato-ai-drainer.service" "$TI/sudo.log"' \
    "rc=$RC · left=$(ls "$TSYS" 2>/dev/null | tr '\n' ' ') · sudo=$(tr '\n' '|' <"$TI/sudo.log")"

  # ── (i3) THE ROOT REFUSAL (agent-infra#4450) ─────────────────────────────────────────────────────
  # ⛔ THE DEFECT THIS CLOSES: `sudo bash install-drainer-timer.sh` rendered `User=root` into a unit whose
  # `$AI` belonged to `cmux`, and every tick after that created root-owned `wt-drainer-*` checkouts the
  # non-root drainer could neither read nor delete. `INSTALLER_EUID` is the seam that makes the guard
  # exercisable without being root.
  TIROOT="$ROOT/inst-root"; mkdir -p "$TIROOT/o"
  runguard() { # runguard <extra env...> → sets RC / OUTI
    OUTI="$(env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIROOT/units" TEMPLATES_DIR="$TPL" DRAINER="$DRAINER" \
        DRAINER_STATE="$TIROOT/deep/state" DRAINER_O="$TIROOT/o" INSTALLER_EUID=0 "$@" \
        bash "$INSTALLER" --dry-run 2>&1)"; RC=$?
  }
  runguard
  check "(i3) an install as root over a NON-root-owned tree is REFUSED (the ownership mismatch is the defect)" \
    '[ "$RC" -ne 0 ] && grep -q "REFUSING" <<<"$OUTI" && grep -qi "not root-owned" <<<"$OUTI"' \
    "rc=$RC · $(printf '%s' "$OUTI" | grep REFUSING | head -1)"
  runguard DRAINER_ALLOW_ROOT=1
  check "(i3) …and DRAINER_ALLOW_ROOT=1 CANNOT override the mismatch (it only ever permits a root-owned host)" \
    '[ "$RC" -ne 0 ] && grep -q "cannot override an OWNERSHIP MISMATCH" <<<"$OUTI"' \
    "rc=$RC · $(printf '%s' "$OUTI" | grep REFUSING | head -1)"
  runguard BOX_LIB=/nonexistent
  check "(i3) an unresolvable box.sh FAILS CLOSED — an ownership question that cannot be asked is not answered" \
    '[ "$RC" -ne 0 ] && grep -q "BOX_LIB=/nonexistent" <<<"$OUTI"' "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  printf 'box_uid_owner() { printf "0\\n"; }\n' >"$TIROOT/rootbox.sh"
  runguard BOX_LIB="$TIROOT/rootbox.sh"
  check "(i3) a PROVEN root-owned tree is still refused by default (a root dispatcher leaks worktrees nobody else can reap)" \
    '[ "$RC" -ne 0 ] && grep -q "DRAINER_ALLOW_ROOT=1" <<<"$OUTI"' "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  runguard BOX_LIB="$TIROOT/rootbox.sh" DRAINER_ALLOW_ROOT=1
  check "(i3) …and passes once the operator accepts a genuinely root-owned host (both conditions, in order)" \
    '[ "$RC" -eq 0 ]' "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"
  # ⛔ `--status` AND `--uninstall` MUST NEVER BE GATED. Refusing to REPORT a broken box is how the box
  # stays broken, and removal is the one path that must always work (#4002's own rule).
  mkdir -p "$TIROOT/units"
  cp "$TPL/eldato-ai-drainer.service" "$TPL/eldato-ai-drainer.timer" "$TIROOT/units/"
  OUTI="$(env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIROOT/units" TEMPLATES_DIR="$TPL" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIROOT/deep/state" DRAINER_O="$TIROOT/o" INSTALLER_EUID=0 BOX_LIB=/nonexistent \
      bash "$INSTALLER" --status 2>&1)"; RC=$?
  check "(i3) --status is NOT gated as root (a read must always report, even with an unusable BOX_LIB)" \
    '! grep -q "REFUSING" <<<"$OUTI"' "rc=$RC · $(printf '%s' "$OUTI" | head -1)"
  OUTI="$(env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIROOT/units" TEMPLATES_DIR="$TPL" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIROOT/deep/state" DRAINER_O="$TIROOT/o" INSTALLER_EUID=0 BOX_LIB=/nonexistent \
      bash "$INSTALLER" --uninstall 2>&1)"; RC=$?
  check "(i3) …and neither is --uninstall (removal must work even when the guard's own inputs do not)" \
    '[ "$RC" -eq 0 ] && [ ! -f "$TIROOT/units/eldato-ai-drainer.timer" ] && [ ! -f "$TIROOT/units/eldato-ai-drainer.service" ] && ! grep -q "REFUSING" <<<"$OUTI"' \
    "rc=$RC · $(printf '%s' "$OUTI" | tail -1)"

  # ── (i4) `--status` GRADES User= AND KillMode=, AND PUBLISHES ITS PRECEDENCE ─────────────────────
  # ⛔ A verb whose exit code is the contract cannot report only the FIRST thing it noticed. Before this
  # change each arm `return`ed, so a unit with a stale cap AND `User=root` printed one line and an
  # operator who fixed it re-ran the verb to discover the second. Precedence is `6 > 7 > 3/5/0`.
  TIP="$ROOT/inst-grade"; mkdir -p "$TIP/units"
  grade() { # grade <printf-%b body appended to a clean [Service]> → sets RC / OUTI
    # `%b`, not `%s`: the arm passes the body as one argument with its newlines escaped, so it is the
    # printf that turns them into lines (a `%s` here would write the literal two characters, and every
    # "the directive is absent" arm below would then be measuring a unit with no directive by accident).
    { printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh"
      printf '%b' "$1"; } >"$TIP/units/eldato-ai-drainer.service"
    printf '[Timer]\nOnUnitActiveSec=20min\n' >"$TIP/units/eldato-ai-drainer.timer"
    OUTI="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIP/units" DRAINER="$DRAINER" \
        DRAINER_STATE="$TIP/state" DRAINER_O="$TIP" bash "$INSTALLER" --status 2>&1)"; RC=$?
  }
  grade ''
  check "(i4) a clean override unit grades rc 0 and PRINTS the owner it will run as" \
    '[ "$RC" -eq 0 ] && grep -q "User: cmux" <<<"$OUTI" && grep -q "KillMode: process" <<<"$OUTI"' \
    "rc=$RC · $(grep -E 'User:|KillMode:' <<<"$OUTI" | tr '\n' ' ')"
  grade 'KillMode=control-group\n'
  check "(i4) a unit whose LAST KillMode= is control-group exits 7 and NAMES it (last-wins, like systemd)" \
    '[ "$RC" -eq 7 ] && grep -q "UNSAFE KILLMODE" <<<"$OUTI" && grep -q "control-group" <<<"$OUTI"' \
    "rc=$RC · $(grep -E 'KILLMODE' <<<"$OUTI" | head -1)"
  printf '[Service]\nUser=root\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh" >"$TIP/units/eldato-ai-drainer.service"
  OUTI="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIP/units" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIP/state" DRAINER_O="$TIP" bash "$INSTALLER" --status 2>&1)"; RC=$?
  check "(i4) …a unit that runs as root exits 6 and NAMES the leak it would cause" \
    '[ "$RC" -eq 6 ] && grep -q "UNSAFE USER" <<<"$OUTI" && grep -q "root-owned" <<<"$OUTI"' \
    "rc=$RC · $(grep -E 'UNSAFE USER' <<<"$OUTI" | head -1)"
  printf '[Service]\nKillMode=process\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh" >"$TIP/units/eldato-ai-drainer.service"
  OUTI="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIP/units" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIP/state" DRAINER_O="$TIP" bash "$INSTALLER" --status 2>&1)"; RC=$?
  check "(i4) …a unit with NO User= exits 6 too, because systemd.exec(5) resolves the absence to ROOT" \
    '[ "$RC" -eq 6 ] && grep -q "NO usable User=" <<<"$OUTI"' \
    "rc=$RC · $(grep -E 'UNSAFE USER' <<<"$OUTI" | head -1)"
  # BOTH defects at once: the precedence and the "print every applicable warning" contract.
  printf '[Service]\nUser=0\nKillMode=control-group\nExecStart=/bin/bash %s\n' "$T4/drainer-fresh.sh" >"$TIP/units/eldato-ai-drainer.service"
  printf 'Environment=LANE_TIMEOUT=7200\n' >>"$TIP/units/eldato-ai-drainer.service"
  OUTI="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIP/units" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIP/state" DRAINER_O="$TIP" bash "$INSTALLER" --status 2>&1)"; RC=$?
  check "(i4) with BOTH defects the exit code is 6 (user) and the run prints the USER, KILLMODE and CAP warnings together" \
    '[ "$RC" -eq 6 ] && grep -q "UNSAFE USER" <<<"$OUTI" && grep -q "UNSAFE KILLMODE" <<<"$OUTI" && grep -q "STALE PIN" <<<"$OUTI"' \
    "rc=$RC · warnings=$(grep -oE 'UNSAFE USER|UNSAFE KILLMODE|STALE PIN' <<<"$OUTI" | tr '\n' ' ')"
  # …and with the user defect removed the SAME unit yields 7, so `7` is reachable on its own.
  printf '[Service]\nUser=cmux\nKillMode=control-group\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=7200\n' \
      "$T4/drainer-fresh.sh" >"$TIP/units/eldato-ai-drainer.service"
  OUTI="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIP/units" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIP/state" DRAINER_O="$TIP" bash "$INSTALLER" --status 2>&1)"; RC=$?
  check "(i4) …and 7 outranks the cap's 3, so KillMode is graded ahead of a stale pin" \
    '[ "$RC" -eq 7 ] && grep -q "UNSAFE KILLMODE" <<<"$OUTI" && grep -q "STALE PIN" <<<"$OUTI"' \
    "rc=$RC · $(grep -oE 'UNSAFE KILLMODE|STALE PIN' <<<"$OUTI" | tr '\n' ' ')"

  # ⛔ …AND THE POSITION DOES NOT MATTER (round-3 review, MEASURED): a malformed header at the END leaves
  # every directive ABOVE it readable, so grading only what it can still see reported rc 0 "clean" over a
  # unit `systemd-analyze verify` says "failed to load properly". The `!unloadable:` signal is what makes
  # the position irrelevant.
  mkdir -p "$TIP/units"
  printf '[Service]\nUser=cmux\nKillMode=process\nExecStart=/bin/bash %s\nEnvironment=LANE_TIMEOUT=14400\n[Service] trailing-garbage\n' \
      "$T4/drainer-fresh.sh" >"$TIP/units/eldato-ai-drainer.service"
  printf '[Timer]\nOnUnitActiveSec=20min\n' >"$TIP/units/eldato-ai-drainer.timer"
  OUTI="$(unset LANE_TIMEOUT LANE_BACKSTOP_S; env PATH="$T/bin:$PATH" SYSTEMD_UNIT_DIR="$TIP/units" DRAINER="$DRAINER" \
      DRAINER_STATE="$TIP/state" DRAINER_O="$TIP" bash "$INSTALLER" --status 2>&1)"; RC=$?
  check "(i4) …nor is a unit whose malformed header sits at the END ever rc 0 — the directives above it being readable is not the question" \
    '[ "$RC" -eq 5 ] && grep -q "UNLOADABLE UNIT" <<<"$OUTI"' \
    "rc=$RC · $(grep -E 'UNLOADABLE' <<<"$OUTI" | head -1)"
  rm -rf "$TIP/units"
  cp "$T4/svc.bak" "$T4/units/eldato-ai-drainer.service"
else
  bad "installer missing at $INSTALLER"
fi

# ── (o1) A ROOT TICK MUST NOT ADOPT A NON-ROOT STATE DIR (agent-infra#4450) ──────────────────────
# ⛔ THE MEASURED LEAK. `sudo bash install-drainer-timer.sh` rendered `User=root`, so every tick ran as
# root with `AI=/home/cmux/orchestrator-ai`, and `mkdir -p "$AI/state"` created ROOT-owned
# `wt-drainer-*` checkouts inside a directory owned by `cmux` — which the non-root drainer could then
# neither read (`git status` → `dubious ownership`) nor delete. ~95 GB across the cells. The mismatch is
# detectable BEFORE anything is created, which is the whole point of the guard sitting above `mkdir -p`:
# a refusal that has already made a directory is a refusal that has already done the damage.
echo "== root tick vs a non-root state dir (#4450) =="
o_rg="$ROOT/o-rootg"; ai_rg="$ROOT/ai-rootg"
mkdir -p "$o_rg/bg"
OUTI="$(env O="$o_rg" AI="$ai_rg/deep/state" SEED_REPO="$SEED" SEED_REF="$SEED_REF" DRAINER_UID=0 \
    DISPATCH="$DISPATCH" TARGET_LANES=1 bash "$DRAINER" 2>&1)"; RC=$?
check "(o1) a uid-0 tick over a state dir its own user does not own is REFUSED (rc 1) and says so" \
  '[ "$RC" -eq 1 ] && grep -q "REFUSING" <<<"$OUTI" && grep -q "not root-owned" <<<"$OUTI"' \
  "rc=$RC · $(printf '%s' "$OUTI" | head -1)"
check "(o1) …and it creates NOTHING: the refusal is above mkdir -p, so no root-owned tree exists to clean up" \
  '[ ! -e "$ai_rg" ]' "state dir=$( [ -e "$ai_rg" ] && echo CREATED || echo absent )"
check "(o1) …and the refusal goes to STDERR, never into the log inside the state dir it is refusing" \
  '[ ! -e "$ai_rg/logs/ai-drainer.log" ]' "log=$( [ -e "$ai_rg/logs/ai-drainer.log" ] && echo present || echo absent )"
OUTI="$(env O="$o_rg" AI="$ai_rg/state" SEED_REPO="$SEED" SEED_REF="$SEED_REF" DRAINER_UID=0 \
    DRAINER_BOX_LIB=/nonexistent DISPATCH="$DISPATCH" TARGET_LANES=1 bash "$DRAINER" 2>&1)"; RC=$?
check "(o1) an unreadable ownership question FAILS CLOSED (a missing box.sh is not a licence to install as root)" \
  '[ "$RC" -eq 1 ] && grep -q "REFUSING" <<<"$OUTI" && grep -q "box_uid_owner" <<<"$OUTI"' \
  "rc=$RC · $(printf '%s' "$OUTI" | head -1)"
# ⛔ AND THE POSITIVE CONTROL: a NON-root tick is untouched by the guard. Without this, "the guard
# refuses" and "the guard refuses everything" are indistinguishable.
reset_run
RUN_TARGET=1
run_drainer_fg rgok
check "(o1) …while the normal NON-root tick is unaffected (one lane still dispatched)" \
  '[ "$LAST_RC" -eq 0 ] && [ "$(dispatched "$LAST_AI/logs/ai-drainer.log")" = 1 ]' \
  "rc=$LAST_RC dispatched=$(dispatched "$LAST_AI/logs/ai-drainer.log")"
reset_run

# ── (o2) A FAILED DISPATCH LEAVES NO WORKTREE AND NO BRIEF BEHIND (agent-infra#4450) ─────────────
# ⛔ THE PRE-SIDECAR WINDOW. The dispatch loop creates a worktree, hands it to `$DISPATCH`, and only THEN
# writes the two sidecars. A failure in that window left a checkout with no sidecar — and a sidecarless
# tree is UNKNOWN by design (#2800 ARM (i)), so the reaper leaves it for an operator: every refused
# dispatch donated a permanent ~200 MB worktree plus an orphan brief. Nothing about it is ambiguous: this
# tick made it, no lane ever ran in it.
echo "== pre-sidecar rollback (#4450) =="
printf '#!/usr/bin/env bash\nexit 1\n' >"$ROOT/refuse-dispatch.sh"
chmod +x "$ROOT/refuse-dispatch.sh"
reset_run
RUN_TARGET=1 RUN_DISPATCH="$ROOT/refuse-dispatch.sh"
run_drainer_fg rb
check "(o2) a REFUSED dispatch removes the worktree it had already created" \
  '[ "$LAST_RC" -ne 0 ] && [ -z "$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null)" ]' \
  "rc=$LAST_RC left=$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null | tr '\n' ' ')"
check "(o2) …and the per-lane brief written for it, so no orphan brief outlives the lane that never ran" \
  '[ -z "$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null)" ]' \
  "briefs=$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null | tr '\n' ' ')"
check "(o2) …and it is NOT quarantined: a tree this tick made for a dispatch that never ran is not a hold" \
  '! grep -q "HELD:" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'HELD:|FAIL: dispatcher' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -2 | tr '\n' ' ')"
reset_run
RUN_TARGET=1 FAKE_NO_PIDFILE=1
run_drainer_fg rb2
check "(o2) a dispatcher that returns 0 but records NO pid loses its worktree and brief too (the lane is untrackable)" \
  '[ "$LAST_RC" -ne 0 ] && [ -z "$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null)" ] && [ -z "$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null)" ] && grep -q "cannot be counted or settled" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC left=$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null | tr '\n' ' ')"
reset_run
# ⛔ A REALISTIC PARTIAL `git worktree add`: a failing post-checkout hook makes git create the directory
# and its `.git` link and THEN fail (measured: rc 1, `.git` present). That is the exact shape the old
# gate quarantined for ever as `HELD: UNCOMMITTED WORK` — a tree with a `.git` that `git status` cannot
# report on, produced by an `add` that never completed.
PSEED="$ROOT/seed-partial"; mkdir -p "$PSEED"
git -C "$PSEED" init -q >/dev/null 2>&1
git -C "$PSEED" -c user.email=t@t -c user.name=t commit -q --allow-empty -m s >/dev/null 2>&1
PREF="$(git -C "$PSEED" rev-parse HEAD)"
printf '#!/bin/sh\nexit 1\n' >"$PSEED/.git/hooks/post-checkout"
chmod +x "$PSEED/.git/hooks/post-checkout"
reset_run
RUN_TARGET=1 RUN_SEED_REPO="$PSEED" RUN_SEED_REF="$PREF"
run_drainer_fg pa
check "(o2) a PARTIAL worktree add (dir + .git, then a failed hook) is ROLLED BACK — not left as a permanent hold" \
  '[ "$LAST_RC" -ne 0 ] && [ -z "$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null)" ] && grep -q "cannot create a worktree" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC left=$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null | tr '\n' ' ')"
check "(o2) …and it is NOT reported as HELD: UNCOMMITTED WORK (nothing ever ran in it, so nothing was measured)" \
  '! grep -q "HELD:" "$LAST_AI/logs/ai-drainer.log"' \
  "$(grep -E 'HELD:|cannot create a worktree' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | tail -2 | tr '\n' ' ')"
# ⛔ …AND THE OTHER HALF OF THAT MODE, which is the dangerous direction. `partial-add` drops the
# cleanliness question ONLY because the tree did not exist before the tick. The moment something DID run
# in it — the dispatch-failure path — the FULL gate applies, and a tree with work in it is quarantined
# rather than deleted, brief included (that brief says which slice window the salvage session should
# work). A dispatcher that soils the checkout and then refuses is exactly that case, and it is
# deterministic: the lane name carries the pid and the clock, so nothing here has to predict it.
echo
printf '#!/usr/bin/env bash\nprintf "half-done\\n" >"$2/WIP.md"\nexit 1\n' >"$ROOT/soiling-dispatch.sh"
chmod +x "$ROOT/soiling-dispatch.sh"
reset_run
RUN_TARGET=1 RUN_DISPATCH="$ROOT/soiling-dispatch.sh"
run_drainer_fg rb3
check "(o2) a dispatch that FAILED after work appeared in the checkout is QUARANTINED, not deleted" \
  '[ "$LAST_RC" -ne 0 ] && [ -n "$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null)" ] && grep -q "HELD:" "$LAST_AI/logs/ai-drainer.log"' \
  "rc=$LAST_RC tree=$(ls -d "$LAST_AI"/wt-drainer-* 2>/dev/null | tr '\n' ' ')"
check "(o2) …and its per-lane BRIEF survives the rollback, because a HELD tree is one an operator must salvage" \
  '[ -n "$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null)" ]' \
  "briefs=$(ls "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null | tr '\n' ' ')"
rm -rf "$LAST_AI"/wt-drainer-* "$LAST_AI"/state/drainer-brief-ai-drain-*.md 2>/dev/null
reset_run

# ── (o3) ORPHAN BRIEFS AND DANGLING SIDECARS ARE PRUNED; LIVE ONES ARE NOT (agent-infra#4450) ─────
# ⛔ TWO POPULATIONS THE WORKTREE LOOP CAN NEVER REACH, because it is keyed on the TREE: a per-lane brief
# whose lane is gone, and a `.lane-pid`/`.lane-held` whose tree is gone. Both accumulated one file per
# lane per tick. The guard that must NOT be lost: a sidecar for a lane that might still be alive is not
# litter, so `$O/bg/<name>.pid` alive (or a lane record) keeps it.
echo "== orphan brief / dangling sidecar pruning (#4450) =="
reset_run
o_pr="$ROOT/o-pr"; ai_pr="$ROOT/ai-pr"; mkdir -p "$o_pr/bg" "$ai_pr/state/lanes"
printf 'x\n' >"$ai_pr/state/drainer-brief-ai-drain-777777-01-1.md"
printf '99999999' >"$ai_pr/wt-drainer-ai-drain-777777-01-1.lane-pid"
printf 'gone\n' >"$ai_pr/wt-drainer-ai-drain-777777-01-2.lane-held"
printf 'latest brief\n' >"$ai_pr/state/drainer-brief.md"
bash "$ROOT/nonblocking-dispatch.sh" 60 0 /dev/null & LP_PID=$!
echo "$LP_PID" >>"$ROOT/pids"
printf '%s' "$LP_PID" >"$o_pr/bg/ai-drain-777777-01-3.pid"
printf '%s' "$LP_PID" >"$ai_pr/wt-drainer-ai-drain-777777-01-3.lane-pid"
printf 'x\n' >"$ai_pr/state/drainer-brief-ai-drain-777777-01-3.md"
RUN_TARGET=0
run_drainer_fg pr
check "(o3) an ORPHAN per-lane brief (no tree, no record, no live pid) is pruned" \
  '[ ! -e "$ai_pr/state/drainer-brief-ai-drain-777777-01-1.md" ]' \
  "orphan=$( [ -e "$ai_pr/state/drainer-brief-ai-drain-777777-01-1.md" ] && echo present || echo gone )"
check "(o3) …and so are the DANGLING sidecars, in both spellings" \
  '[ ! -e "$ai_pr/wt-drainer-ai-drain-777777-01-1.lane-pid" ] && [ ! -e "$ai_pr/wt-drainer-ai-drain-777777-01-2.lane-held" ]' \
  "pid=$( [ -e "$ai_pr/wt-drainer-ai-drain-777777-01-1.lane-pid" ] && echo present || echo gone ) held=$( [ -e "$ai_pr/wt-drainer-ai-drain-777777-01-2.lane-held" ] && echo present || echo gone )"
check "(o3) …but a LIVE lane's sidecar AND brief both survive (a sidecar is not litter when its lane may still run)" \
  '[ -f "$ai_pr/wt-drainer-ai-drain-777777-01-3.lane-pid" ] && [ -f "$ai_pr/state/drainer-brief-ai-drain-777777-01-3.md" ]' \
  "sidecar=$( [ -f "$ai_pr/wt-drainer-ai-drain-777777-01-3.lane-pid" ] && echo kept || echo PRUNED ) brief=$( [ -f "$ai_pr/state/drainer-brief-ai-drain-777777-01-3.md" ] && echo kept || echo PRUNED )"
check "(o3) …and \`drainer-brief.md\` — the LATEST brief an operator reads — is never touched" \
  '[ -f "$ai_pr/state/drainer-brief.md" ]' "latest=$( [ -f "$ai_pr/state/drainer-brief.md" ] && echo kept || echo GONE )"
check "(o3) …and the tick COUNTS what it removed under its own token, never as REAPED (no worktree was removed here)" \
  'grep -q "PRUNED: 3 orphaned lane artifact" "$ai_pr/logs/ai-drainer.log" && ! grep -q "REAPED: " "$ai_pr/logs/ai-drainer.log"' \
  "$(grep -oE 'PRUNED: [0-9]+|REAPED: [0-9]+' "$ai_pr/logs/ai-drainer.log" 2>/dev/null | tr '\n' ' ')"
reset_run

# ── (o4) AN UNREADABLE CHECKOUT SAYS *WHY* (agent-infra#4450) ───────────────────────────────────
# ⛔ `git status`'s stderr was `/dev/null`, and the commonest why is NOT in the exit code: a root-owned
# tree under a non-root user produces `fatal: detected dubious ownership in repository at …`, and a
# vanished gitdir produces `fatal: not a git repository: …`. Both are rc 128 with entirely different
# remedies, so `its state could not be read (git status rc=128)` was a hold nobody could act on — which
# is how those root-owned trees survived while the log said only "unreadable".
echo "== the unreadable-checkout diagnostic (#4450) =="
reset_run
o_se="$ROOT/o-se"; ai_se="$ROOT/ai-se"; mkdir -p "$o_se/bg" "$ai_se/state/lanes"
wt_se="$ai_se/wt-drainer-ai-drain-666666-01-1"
mkdir -p "$wt_se"
printf 'gitdir: %s/does-not-exist\n' "$ai_se" >"$wt_se/.git"
sleep 0 & DEAD_SE=$!; wait "$DEAD_SE" 2>/dev/null
printf '%s' "$DEAD_SE" >"$wt_se.lane-pid"
RUN_TARGET=0
run_drainer_fg se
# Compare against THIS host's git stderr rather than one version's phrasing: Git <2.56 emits
# `fatal: not a git repository: …`, while Git 2.56+ emits `fatal: gitfile does not point to a valid repository: …`.
git_err_se="$(git --no-optional-locks -C "$wt_se" status --porcelain 2>&1 >/dev/null || true)"
git_err_se="$(printf '%s' "$git_err_se" | tr '\r\n\t' '   ' | cut -c1-120 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
check "(o4) the HELD line carries git's OWN words, so the operator knows which remedy applies" \
  '[ -n "$git_err_se" ] && grep -q "HELD:" "$LAST_AI/logs/ai-drainer.log" && grep -qF "git status rc=128: $git_err_se" "$LAST_AI/logs/ai-drainer.log"' \
  "want=[$git_err_se] got=$(grep -oE 'its state could not be read \([^)]*\)' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | head -1)"
check "(o4) …and the summary stays ONE log line (CR/LF/TAB are flattened, so a TAB-delimited log stays parseable)" \
  '[ "$(grep -c "HELD:" "$LAST_AI/logs/ai-drainer.log")" -eq 1 ] && [ "$(awk -F"\t" "NF>2" "$LAST_AI/logs/ai-drainer.log" | wc -l)" -eq 0 ]' \
  "extra-field lines=$(awk -F'\t' 'NF>2' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | wc -l | tr -d ' ')"
reset_run

# ── the LAUNCHER's refusals (the silent-sharing failures, by name) ───────────────────────────
echo "== multi-repo-controller refusals =="
if [ -f "$LAUNCHER" ]; then
  r="$ROOT/mr"; mkdir -p "$r/pin"; printf 'deadbeef\n' >"$r/pin/HARNESS-PIN"
  out="$(OR="" REPO="$SEED" O="$r/state" HARNESS_PIN="$r/pin/HARNESS-PIN" bash "$LAUNCHER" 2>&1)"; rc=$?
  check "launcher: an unset OR is REFUSED (never defaulted)" '[ "$rc" -ne 0 ] && grep -q -- "OR is unset" <<<"$out"'
  out="$(OR=o/r REPO="$SEED" O="$r/state" HARNESS_PIN="$r/pin/HARNESS-PIN" bash "$LAUNCHER" 2>&1)"; rc=$?
  check "launcher: a MISSING state dir is refused with the init remedy" \
    '[ "$rc" -ne 0 ] && grep -q -- "--init" <<<"$out"'
  check "launcher: a refusal does not CREATE the state dir it refuses" '[ ! -d "$r/state" ]'
  mkdir -p "$r/state"
  out="$(OR=o/r REPO="$SEED" O="$r/state" HARNESS_PIN="$r/pin/HARNESS-PIN" O_PRIMARY="$r/state" bash "$LAUNCHER" 2>&1)"; rc=$?
  check "launcher: O equal to the PRIMARY state dir is refused" \
    '[ "$rc" -ne 0 ] && grep -q -- "IS the primary controller" <<<"$out"'
  out="$(OR=o/r REPO="$SEED" O="$r/state" HARNESS_PIN="$r/pin/HARNESS-PIN" PIN_PRIMARY="$r/pin/HARNESS-PIN" bash "$LAUNCHER" 2>&1)"; rc=$?
  check "launcher: HARNESS_PIN equal to the PRIMARY pin is refused" \
    '[ "$rc" -ne 0 ] && grep -q -- "primary controller.s pin" <<<"$out"'
  # A differently-SPELLED path to the primary pin is the same pin.
  out="$(OR=o/r REPO="$SEED" O="$r/state" HARNESS_PIN="$r/pin/./HARNESS-PIN" PIN_PRIMARY="$r/pin/HARNESS-PIN" bash "$LAUNCHER" 2>&1)"; rc=$?
  check "launcher: a non-canonical path to the PRIMARY pin is refused too" \
    '[ "$rc" -ne 0 ] && grep -q -- "primary controller.s pin" <<<"$out"'
  : >"$r/pin/EMPTY"
  out="$(OR=o/r REPO="$SEED" O="$r/state" HARNESS_PIN="$r/pin/EMPTY" bash "$LAUNCHER" --check 2>&1)"; rc=$?
  check "launcher: an EMPTY pin is refused" '[ "$rc" -ne 0 ] && grep -q -- "absent or empty" <<<"$out"'
else
  bad "launcher missing at $LAUNCHER"
fi

# ── THE FLEET LINE: EXPECTED vs PUBLISHED (agent-infra#3446) ──────────────────────────────────
# A drainer measures THIS box (target, census, guards), so a tick that tops up one box while four of
# five cells have gone silent is inert for the fleet and looks healthy from inside. MEASURED
# 2026-11-04: `cmux vm ls` reported 5 of 5 machines running while `refs/boxes/*` held ONE ref, and the
# conclusion drawn was "there is no usable remote capacity" while ~87 lanes sat idle. Each tick now
# reports the reconciliation, and these arms grade that it is taken — and that it never fabricates a
# healthy one when the instrument is missing.
echo
# ⚠️ RUNNING THIS SUITE FROM A LANE WORKTREE: a direct `bash scripts/orchestrator-harness/ai-drainer.test.sh`
# is refused by the worktree guard (`Working-tree discard blocked … script-indirection`) because it reads
# every `bash <operand>` in this file and several are `$VAR` paths — this suite's own fixture dispatcher
# included, so changing the SPELLING does not lift it (measured 2026-11-05). The route that works is the
# shard runner, which invokes the suite by a literal path:
#   HARNESS_SUITE_ALLOW_LIVE_CELL=1 BASH_SHARD_SLICE=<i>/<n> bash scripts/run-bash-shards.sh
# Recorded on #3243. CI is unaffected — the same glob covers this file there.
echo "== the fleet line (#3446) =="
reset_run
RUN_EXPECTED="cell-1:10.0.0.1 cell-2:10.0.0.2"
run_drainer_fg fleet
FL="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(f1) every tick that owns the lock logs ONE fleet line ($(printf '%s' "$FL" | head -1))" \
  '[ "$(grep -c "fleet:" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)" -eq 1 ]'
check "(f2) the line carries expected/published/INELIGIBLE and its source" \
  'grep -q "fleet: expected=2 " <<<"$FL" && grep -q "published=" <<<"$FL" && grep -q "INELIGIBLE=" <<<"$FL" && grep -q "src=roster" <<<"$FL"'
# ⛔ THE CHANNEL HERE HAS NO ORIGIN, SO THE READING IS `UNREADABLE` — NOT `published=0`. A zero would be
# a claim that nobody publishes on a fleet whose channel was never read, which is the defect itself.
check "(f3) an unreadable channel reads published=UNREADABLE, never published=0" \
  'grep -q "published=UNREADABLE" <<<"$FL" && ! grep -q "published=0" <<<"$FL"'
# And with NO instrument beside the drainer the tick still says so, by name: silence here would make a
# box that cannot see the fleet indistinguishable from one on a healthy fleet.
reset_run
RUN_EXPECTED="cell-1:10.0.0.1"
RUN_CAPACITY_MOD="$ROOT/no-such-capacity.sh"
run_drainer_fg fleet2
FL2="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(f4) a missing instrument is NAMED (why=capacity.sh-unreachable), never silence ($(printf '%s' "$FL2" | head -1))" \
  'grep -q "why=capacity.sh-unreachable" <<<"$FL2" && grep -q "expected=UNKNOWN" <<<"$FL2"'
# ⛔ "ABSENT" AND "PRESENT BUT STALE" ARE DIFFERENT STATES WITH DIFFERENT REMEDIES (review round 2).
# The stale case is a module that sources cleanly and lacks `cap_fleet_line` — the case the controller's
# own `declare -f` interface gate exists for. Naming a present file "unreachable" sends the operator to
# the wrong remedy, and `published=UNKNOWN` is outside the vocabulary the instrument emits.
reset_run
RUN_EXPECTED="cell-1:10.0.0.1"
RUN_CAPACITY_MOD="$ROOT/stale-capacity.sh"
printf 'true\n' > "$ROOT/stale-capacity.sh"
run_drainer_fg fleet3
FL3="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(f5) a STALE instrument is named as such (why=capacity.sh-incomplete, never 'unreachable': $(printf '%s' "$FL3" | head -1))" \
  'grep -q "why=capacity.sh-incomplete" <<<"$FL3" && ! grep -q "why=capacity.sh-unreachable" <<<"$FL3" && grep -q "published=UNREADABLE" <<<"$FL3"'
reset_run
# ⛔ …AND THE GUARDED SEED FALLBACK FIRES, IT IS NOT ONLY THE REFUSAL BRANCH (fresh review round 10, P2):
# (f7) exercises "nothing configured" with an ORIGINLESS seed, so deleting the accepting arm of the
# comparison left every drainer arm green while the path the docs rely on ("a hand-run tick, the macOS
# arm, a box whose unit predates this") was gone.
SEEDW="$ROOT/seed-with-origin"
git init -q "$SEEDW" 2>/dev/null
( cd "$SEEDW" && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m s \
  && git remote add origin "https://github.com/daniel-ospina/agent-infra.git" ) >/dev/null 2>&1
reset_run
RUN_EXPECTED="cell-1:10.0.0.1"
RUN_NO_FLEET_REPO=1 RUN_SEED_REPO="$SEEDW"
run_drainer_fg seedmatch
FL8="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(f8) an unset channel falls back to a seed whose ORIGIN IS the fleet repo, and says which ($(printf '%s' "$FL8" | head -1))" \
  'grep -q "chan=github.com/daniel-ospina/agent-infra" <<<"$FL8" && ! grep -q "why=channel-unverified" <<<"$FL8"'
SEEDF="$ROOT/seed-foreign"
git init -q "$SEEDF" 2>/dev/null
( cd "$SEEDF" && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m s \
  && git remote add origin "https://github.com/daniel-ospina/tortoise.git" ) >/dev/null 2>&1
reset_run
RUN_EXPECTED="cell-1:10.0.0.1"
RUN_NO_FLEET_REPO=1 RUN_SEED_REPO="$SEEDF"
run_drainer_fg seedforeign
FL8F="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(f8) …while a FOREIGN seed origin still REFUSES ($(printf '%s' "$FL8F" | head -1))" \
  'grep -q "why=channel-unverified" <<<"$FL8F"'
# ⛔ A SKIPPING TICK STILL REPORTS THE FLEET (fresh review round 7, P2). The line is taken BEFORE the
# guards for the same reason the beat is: a swap-bound or load-bound box skips every tick in steady state,
# and a reading taken only after a dispatch would make every skip look like a silent fleet. Moving the
# call below the guards (the plausible "fix" for a slow tick) left all five arms above green while every
# skipping tick went blind — so the position itself is graded here. The skip is forced with LOAD (the
# swap seam is deliberately unset by the harness so the real box cannot mask it).
reset_run
RUN_EXPECTED="cell-1:10.0.0.1"
RUN_NCPU=4 RUN_LOAD=3300 RUN_MEM=8192 RUN_TARGET=
run_drainer_fg skip
FL6="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
SK6="$(grep 'SKIP' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null | head -1)"
check "(f6) a SKIPPING tick still logs its ONE fleet line ($(printf '%s' "$FL6" | head -1))" \
  '[ "$(grep -c "fleet:" "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)" -eq 1 ] && grep -q "fleet: expected=1 " <<<"$FL6" && grep -q "SKIP: load" "$LAST_AI/logs/ai-drainer.log"' \
  "SKIP line: ${SK6:-<none>}"
# ⛔ …AND A LANE CHECKOUT IS NOT THE FLEET CHANNEL (fresh review round 7, P1). Unset `FLEET_REPO`/`REPO`
# used to fall back to `SEED_REPO` — this drainer's own lane checkout — so a tick read an agent-infra
# origin and reported `published=0 INELIGIBLE=5` rc 0 for a healthy 3-of-5 fleet, naming every box
# ineligible. Unset now REFUSES, by name, and never publishes a count it did not measure.
reset_run
RUN_EXPECTED="cell-1:10.0.0.1"
RUN_NO_FLEET_REPO=1
run_drainer_fg norepo
FL7="$(grep 'fleet:' "$LAST_AI/logs/ai-drainer.log" 2>/dev/null)"
check "(f7) no channel configured REFUSES by name, never a published=0 reading ($(printf '%s' "$FL7" | head -1))" \
  'grep -q "why=channel-unverified" <<<"$FL7" && grep -q "published=UNREADABLE" <<<"$FL7" && grep -q "expected=UNKNOWN" <<<"$FL7"'
reset_run

echo
printf 'ai-drainer.test: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
