#!/usr/bin/env bash
# reap-runner-orphans.test.sh — the acceptance suite for scripts/reap-runner-orphans.py.
#
# Run: bash scripts/reap-runner-orphans.test.sh
# Exits 0 when every assertion passes, 1 when any fails. With no Python >= 3.12 it prints a SKIP
# notice and exits 0 — an arm that could not run is NOT a passing arm, and the notice says so.
#
# ⛔ ONE TEST PER FUNCTIONALITY, AT THE LARGEST SENSIBLE GRAIN. Owner ruling 2026-12-03: "the code
# should be the design … we don't need mega-granular tests". So this suite asserts exactly three
# things per scenario — the EXIT CODE, the SIGNALLED PID SET read back from `--signal-log`, and the
# STATE-LOG LINE COUNT. It does not pin plan-line wording, JSON key order, note text or log phrasing:
# those belong to the implementation, and a suite that freezes them reds the next time the design
# legitimately improves while proving nothing about the product.
#
# ⛔ THE FOUR SCENARIOS, and why each is the cheapest way to catch a REGRESSION IN BEHAVIOUR:
#   1. CLEAN BOX — a slot with a live listener and a live worker and nothing else. The tool must do
#      NOTHING and say so (exit 0). It is the arm that catches a reaper which starts reaping its own
#      supervision chain the day someone widens the ownership rules.
#   2. THE LEAK, DRY AND ARMED — a reparented job descendant with `RUNNER_TRACKING_ID` and a
#      `RUNNER_TEMP` under the slot's `_work`, older than the floor, in a slot with no live worker.
#      Dry run must find it and signal NOTHING (exit 5, empty log); `--apply` must signal it TERM
#      then KILL, write ONE state-log line, and exit 0. This is the class #4428 exists for.
#   3. EVERY PROTECTION HOLDS — the negative arm, and the important one, because this tool's failure
#      direction is asymmetric: sparing an orphan costs CPU, signalling a live job costs a CI run and
#      is indistinguishable from flakiness. SEVEN decoys that each look exactly like a leaked job root
#      (a detached `run.sh` under a live `RunnerService.js`; a live worker beneath a candidate root; a
#      container-cgroup process; one younger than the floor; one that started after its slot's live
#      worker; a protected `config.sh` child of a genuine orphan; a ZOMBIE) must ALL be spared while a
#      genuine orphan in the same pass IS reaped. The positive controls are part of this arm on
#      purpose: without them, "nothing was signalled" is also what a completely broken fixture
#      produces.
#   4. FAIL CLOSED — an unplaceable live `Runner.Worker` (exit 3: the census cannot say which slot is
#      busy, so it cannot say which is idle), a simulated survivor after SIGKILL (exit 4), and an
#      unreadable proc root (exit 3). A reaper that reports "0 orphans" because it could not read is
#      the false-PASS shape this repo has a gate for.
#
# ⚠️ DECLARED RESIDUAL — one arm cannot be reached here, and it is named instead of implied. The
# `--apply` refusal on a platform without `os.pidfd_open` / `signal.pidfd_send_signal` (exit 3) only
# fires where those are ABSENT, and this suite cannot fake their absence without a seam the tool
# deliberately does not have. It is the one mutation that does not turn this suite red, so a green run
# must not be read as "that refusal is proven".
#
# ⛔ EVERY `--apply` IN THIS SUITE CARRIES `--signal-log`, AND THAT IS A SAFETY PROPERTY, NOT A
# CONVENIENCE. A fixture pid in the 4xxxx range could exist on a busy host, so a real delivery path
# exercised against a fake proc root could signal an unrelated REAL process. With `--signal-log` the
# delivery is a file append, so this suite cannot signal anything at all.
#
# HERMETIC BY CONSTRUCTION. Every run reads a FAKE proc root built under `mktemp -d`, including its
# own `uptime` (a custom `--proc-root` without one is refused by the tool, precisely so a fixture can
# never mix its clocks with the host's), and `--signal-log` makes delivery a file append. `HOME` is
# redirected so slot discovery sees only the fixture. Nothing here reads or writes a real runner, and
# no systemd is required — which is why the suite runs on macOS, where there is no `/proc` at all.
#
# BASH 3.2-SAFE (macOS `/bin/bash` is a host this suite must run on): no `declare -A`, no `mapfile`,
# no `${x,,}`, no `&>>`, no `wait -n`, no `local x=$(cmd)`, and no `… | grep -q` — a `grep -q` that
# exits on its first match closes the pipe under the writer and the pipeline status lies under
# `pipefail` (scripts/check-no-sigpipe-grep.sh). Substring tests use `case`, counts use `awk`.
set -uo pipefail

_SELF="${BASH_SOURCE[0]:-}"; [ -f "$_SELF" ] || _SELF=""
HERE="$(cd "$(dirname "${_SELF:-$0}")" && pwd)" || { printf 'reap-runner-orphans.test.sh: cannot resolve my own directory\n' >&2; exit 2; }
# ⛔ THE DISCRIMINATION SEAM. `RR_REAPER` points this suite at a MUTATED copy of the tool, so an arm
# can be shown to go RED when its mechanism is deleted — a test that passes against a script with the
# arm removed proves nothing. The PR body records the mutation runs.
REAPER="${RR_REAPER:-$HERE/reap-runner-orphans.py}"

# ⛔ A SKIP IS ITS OWN OUTCOME, NEVER A PASS. Reporting green on a box where the tool was never
# executed is how an unmeasured arm reads as a measured one.
find_python() {
    for cand in python3 python3.12 python3.13 python3.14; do
        command -v "$cand" >/dev/null 2>&1 || continue
        if "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)' \
                >/dev/null 2>&1; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

PY=""
if ! PY="$(find_python)" || [ -z "$PY" ]; then
    printf 'SKIP reap-runner-orphans.test.sh — no Python >= 3.12 on this box (tried python3, python3.12, python3.13, python3.14).\n'
    printf 'SKIP No arm ran, so NOTHING was measured: this is not a pass.\n'
    exit 0
fi

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  bad  %s\n' "$1"; }
ck()  { # ck <status-0-means-pass> <name>
    if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi
}
ck_rc() { # ck_rc <expected> <actual> <name>
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected rc $1, got $2)"; fi
}

T="$(mktemp -d "${TMPDIR:-/tmp}/reap-runner-orphans.XXXXXX")" || exit 2
trap 'rm -rf "$T"' EXIT
THOME="$T/home"
UNITS="$T/units"
mkdir -p "$THOME" "$UNITS"

# ── fixture builders ────────────────────────────────────────────────────────────────────────────
# The fake `/proc` is four plain files and two symlinks per process. Pids are deliberately in the
# 4xxxx range so that the SUITE's own pid (which the tool protects as "this process") can never
# collide with a fixture pid and silently protect it.
UPTIME_S=1000
TICKS_PER_S=100

mkroot() { # mkroot <dir>  — a proc root must carry its own uptime (see the header)
    mkdir -p "$1"
    printf '%s.00 2600.00\n' "$UPTIME_S" > "$1/uptime"
}

mkslot() { # mkslot <dir>  — a directory is a slot only with a marker; both markers for realism
    mkdir -p "$1/bin" "$1/_work"
    printf '{}\n' > "$1/.runner"
    : > "$1/bin/Runner.Listener"
    : > "$1/bin/Runner.Worker"
}

mkunit() { # mkunit <unit-name-without-suffix> <slot-dir>  — the installed unit that maps a slot
    # ⛔ THE UNIT IS WHAT MAKES TIER 1 ATTRIBUTE PER SLOT. Without it a `actions.runner.<n>.service`
    # cgroup segment is owned by "some slot", which pools every worker on the box into one idle test
    # and entangles the arms of scenario 3. A real box has these units, so the fixture does too.
    {
        printf '[Service]\n'
        printf 'WorkingDirectory=%s\n' "$2"
        printf 'ExecStart=%s/bin/runsvc.sh\n' "$2"
        printf 'KillMode=process\n'
    } > "$UNITS/actions.runner.$1.service"
}

age_ticks() { # age_ticks <age-seconds> -> the fixture starttime in clock ticks
    printf '%s' "$(( (UPTIME_S - $1) * TICKS_PER_S ))"
}

mkpid() { # mkpid <procroot> <pid> <comm> <state> <ppid> <age-s>
    local dir rest i
    dir="$1/$2"
    mkdir -p "$dir"
    # `/proc/<pid>/stat`: 20 fields after the LAST `)`, because field 2 (`comm`) is parenthesised and
    # may itself contain spaces. Field 22 (`starttime`) is index 19 — the tool reads it that way too.
    rest="$4 $5"
    i=0
    while [ "$i" -lt 17 ]; do rest="$rest 0"; i=$((i + 1)); done
    rest="$rest $(age_ticks "$6")"
    printf '%s (%s) %s\n' "$2" "$3" "$rest" > "$dir/stat"
    : > "$dir/cmdline"
    : > "$dir/environ"
    printf '0::/\n' > "$dir/cgroup"
}

set_ids() { # set_ids <procroot> <pid> <cgroup> <cwd|-> <exe|-> [argv...]
    local dir cg cwd exe
    dir="$1/$2"; cg="$3"; cwd="$4"; exe="$5"
    shift 5
    printf '%s' "$cg" > "$dir/cgroup"
    [ "$cwd" = "-" ] || ln -s "$cwd" "$dir/cwd"
    [ "$exe" = "-" ] || ln -s "$exe" "$dir/exe"
    : > "$dir/cmdline"
    for arg in "$@"; do printf '%s\0' "$arg" >> "$dir/cmdline"; done
}

set_env() { # set_env <procroot> <pid> K=V...
    local dir
    dir="$1/$2"
    shift 2
    : > "$dir/environ"
    for kv in "$@"; do printf '%s\0' "$kv" >> "$dir/environ"; done
}

init1() { # init1 <procroot> — a pid 1 that is not a candidate (ppid 0)
    mkpid "$1" 1 systemd R 0 2000
    set_ids "$1" 1 '0::/' / /usr/lib/systemd/systemd
}

sig_count() { # sig_count <log> <pid> <signal> -> how many such deliveries were recorded
    [ -f "$1" ] || { printf '0'; return 0; }
    awk -v p="$2" -v s="$3" '$1 == p && $2 == s {n++} END {printf "%d", n + 0}' "$1"
}

pid_lines() { # pid_lines <log> <pid> -> how many deliveries name this pid at all
    [ -f "$1" ] || { printf '0'; return 0; }
    awk -v p="$2" '$1 == p {n++} END {printf "%d", n + 0}' "$1"
}

any_records() { # any_records <log>
    [ -f "$1" ] || { printf '0'; return 0; }
    awk 'NF {n++} END {printf "%d", n + 0}' "$1"
}

line_count() { # line_count <file>
    [ -f "$1" ] || { printf '0'; return 0; }
    awk 'END {printf "%d", NR + 0}' "$1"
}

run() { # run <procroot> <statedir> <siglog> [extra args...] -> exit code in $RC, output in $OUT
    local root state log
    root="$1"; state="$2"; log="$3"
    shift 3
    OUT="$(HOME="$THOME" "$PY" "$REAPER" --proc-root "$root" --unit-dir "$UNITS" \
            --state-dir "$state" --signal-log "$log" --clock-ticks "$TICKS_PER_S" "$@" 2>&1)"
    RC=$?
}

printf 'reap-runner-orphans.test.sh — python=%s\n' "$PY"

# ═══════════════════════════════════════════════════════════════════════════════════════════════
# SCENARIO 1 — clean box: a live listener and a live worker, nothing else
# ═══════════════════════════════════════════════════════════════════════════════════════════════
printf '\nscenario 1: clean box (live listener + live worker, no orphans)\n'
S1="$T/p1"; mkroot "$S1"; init1 "$S1"
S1SLOT="$THOME/actions-runner/slot1"; mkslot "$S1SLOT"; mkunit o-r.slot1 "$S1SLOT"
mkpid "$S1" 41021 Runner.Listener R 1 500
set_ids "$S1" 41021 '0::/system.slice/actions.runner.o-r.slot1.service' "$S1SLOT" \
        "$S1SLOT/bin/Runner.Listener" "$S1SLOT/bin/Runner.Listener"
mkpid "$S1" 41022 Runner.Worker R 41021 200
set_ids "$S1" 41022 '0::/system.slice/actions.runner.o-r.slot1.service' \
        "$S1SLOT/_work/o/r" "$S1SLOT/bin/Runner.Worker" "$S1SLOT/bin/Runner.Worker" --job x

run "$S1" "$T/state1" "$T/p1.sig" --dry-run
ck_rc 0 "$RC" "clean box: --dry-run exits 0 (nothing to reap)"
ck "$([ "$(any_records "$T/p1.sig")" = 0 ] && echo 0 || echo 1)" \
   "clean box: the live listener and worker are never signalled"
ck "$([ ! -d "$T/state1" ] && echo 0 || echo 1)" \
   "clean box: a --dry-run does not create the state directory"

# ═══════════════════════════════════════════════════════════════════════════════════════════════
# SCENARIO 2 — the #4428 leak: reaped in --dry-run and in --apply
# ═══════════════════════════════════════════════════════════════════════════════════════════════
printf '\nscenario 2: orphaned job descendant (dry-run finds it, --apply reaps it)\n'
S2="$T/p2"; mkroot "$S2"; init1 "$S2"
S2SLOT="$THOME/actions-runner/slot2"; mkslot "$S2SLOT"; mkunit o-r.slot2 "$S2SLOT"
mkpid "$S2" 42031 bash R 1 900
# `cwd` is the slot ROOT, not `_work`, so only tier 3 can prove ownership here — the environ pairing
# is what this arm exercises. A live worker exists in NO slot, so nothing can clear the candidate.
set_ids "$S2" 42031 '0::/user.slice/user-1000.slice/session-3.scope' "$S2SLOT" /bin/bash \
        /bin/bash -c 'sleep 600'
set_env "$S2" 42031 RUNNER_TRACKING_ID=abc123 \
        "RUNNER_TEMP=$S2SLOT/_work/_temp" "GITHUB_WORKSPACE=$S2SLOT/_work/o/r"

run "$S2" "$T/state2" "$T/p2.sig" --dry-run
ck_rc 5 "$RC" "leak: --dry-run exits 5 (orphans found)"
ck "$([ "$(any_records "$T/p2.sig")" = 0 ] && echo 0 || echo 1)" \
   "leak: --dry-run signals nothing while reporting the orphan"
ck "$([ ! -d "$T/state2" ] && echo 0 || echo 1)" \
   "leak: a --dry-run does not create the state directory"

run "$S2" "$T/state2" "$T/p2.sig" --apply --term-grace 0
ck_rc 0 "$RC" "leak: --apply exits 0 (every signalled pid verified dead at the seam)"
ck "$([ "$(sig_count "$T/p2.sig" 42031 15)" = 1 ] && echo 0 || echo 1)" \
   "leak: the orphan root got SIGTERM"
ck "$([ "$(sig_count "$T/p2.sig" 42031 9)" = 1 ] && echo 0 || echo 1)" \
   "leak: the orphan root got SIGKILL after the TERM"
ck "$([ "$(line_count "$T/state2/runner-orphans-reap.log")" = 1 ] && echo 0 || echo 1)" \
   "leak: the pass appended exactly ONE structured state-log line"

# ═══════════════════════════════════════════════════════════════════════════════════════════════
# SCENARIO 3 — every protection holds, in the SAME pass that reaps a genuine orphan
# ═══════════════════════════════════════════════════════════════════════════════════════════════
printf '\nscenario 3: every protection holds (positive control in the same pass)\n'
S3="$T/p3"; mkroot "$S3"; init1 "$S3"
SA="$THOME/actions-runner/slot-a"; mkslot "$SA"; mkunit o-r.slot-a "$SA"   # (a) detached run.sh under a live RunnerService.js
SB="$THOME/actions-runner/slot-b"; mkslot "$SB"; mkunit o-r.slot-b "$SB"   # (b) a live worker BENEATH a candidate root
SC="$THOME/actions-runner/slot-c"; mkslot "$SC"; mkunit o-r.slot-c "$SC"   # (c) container-cgroup process
SD="$THOME/actions-runner/slot-d"; mkslot "$SD"; mkunit o-r.slot-d "$SD"   # (d) younger than the floor
SE="$THOME/actions-runner/slot-e"; mkslot "$SE"; mkunit o-r.slot-e "$SE"   # (e) started AFTER its slot's live worker
SF="$THOME/actions-runner/slot-f"; mkslot "$SF"; mkunit o-r.slot-f "$SF"   #     positive control: a genuine orphan
SH="$THOME/actions-runner/slot-h"; mkslot "$SH"; mkunit o-r.slot-h "$SH"   # (f) a protected ADMIN CHILD
SI="$THOME/actions-runner/slot-i"; mkslot "$SI"; mkunit o-r.slot-i "$SI"   # (g) a ZOMBIE

# (a) `run.sh` at PPID 1, owned by tier 2 (its argv names `_work`), with a LIVE RunnerService.js
#     beneath it. Only the ancestor rule of the protected set can spare it — slot-a has no worker.
mkpid "$S3" 43050 bash R 1 900
set_ids "$S3" 43050 '0::/system.slice/actions.runner.o-r.slot-a.service' "$SA" /bin/bash \
        /bin/bash "$SA/_work/run.sh"
mkpid "$S3" 43051 node R 43050 850
set_ids "$S3" 43051 '0::/system.slice/actions.runner.o-r.slot-a.service' "$SA/_work" /usr/bin/node \
        /usr/bin/node "$SA/externals/node20/bin/RunnerService.js"

# (b) a candidate root with a LIVE Runner.Worker as its child: the worker is protected by identity
#     and the root by ancestry, so NEITHER may appear in the signal log.
mkpid "$S3" 43042 bash R 1 900
set_ids "$S3" 43042 '0::/system.slice/actions.runner.o-r.slot-b.service' "$SB/_work/o/r" /bin/bash \
        /bin/bash ./job.sh
mkpid "$S3" 43043 Runner.Worker R 43042 800
set_ids "$S3" 43043 '0::/system.slice/actions.runner.o-r.slot-b.service' "$SB/_work/o/r" \
        "$SB/bin/Runner.Worker" "$SB/bin/Runner.Worker" --job y

# (c) a container-managed process (docker cgroup): another owner's unit, excluded before the census.
mkpid "$S3" 43061 redis-server R 1 900
set_ids "$S3" 43061 '0::/system.slice/docker-6673abc.scope' "$SC/_work/o/r" /usr/bin/redis-server \
        /usr/bin/redis-server *:6379

# (d) an orphan younger than the 60 s floor.
mkpid "$S3" 43071 bash R 1 30
set_ids "$S3" 43071 '0::/system.slice/actions.runner.o-r.slot-d.service' "$SD/_work/o/r" /bin/bash \
        /bin/bash ./fresh.sh

# (e) an orphan that started AFTER the slot's live worker: it could be that worker's descendant.
mkpid "$S3" 43081 Runner.Worker R 1 300
set_ids "$S3" 43081 '0::/system.slice/actions.runner.o-r.slot-e.service' "$SE/_work/o/r" \
        "$SE/bin/Runner.Worker" "$SE/bin/Runner.Worker" --job z
mkpid "$S3" 43082 bash R 1 100
set_ids "$S3" 43082 '0::/system.slice/actions.runner.o-r.slot-e.service' "$SE/_work/o/r" /bin/bash \
        /bin/bash ./maybe-live.sh

# (f) a reapable root with a PROTECTED ADMIN PROCESS as its child. The root is a genuine orphan, so
#     it IS signalled; `config.sh` must be spared, because a protected node is a FENCE the descendant
#     walk never crosses. Without this decoy nothing in the fixture exercises that rule at all.
mkpid "$S3" 43095 bash R 1 900
set_ids "$S3" 43095 '0::/system.slice/actions.runner.o-r.slot-h.service' "$SH/_work/o/r" /bin/bash \
        /bin/bash ./parent-of-admin.sh
mkpid "$S3" 43096 bash R 43095 800
set_ids "$S3" 43096 '0::/system.slice/actions.runner.o-r.slot-h.service' "$SH" /bin/bash \
        /bin/bash "$SH/config.sh" --unattended

# (g) a ZOMBIE: reparented, slot-owned, old enough — and already dead. Its pid is held only until
#     the init reaps it, so signalling it is either a no-op or, on a recycled pid, a wrong kill. The
#     state field is the only thing that separates it from a live orphan, so it must be spared.
mkpid "$S3" 43097 sh Z 1 900
set_ids "$S3" 43097 '0::/system.slice/actions.runner.o-r.slot-i.service' "$SI/_work/o/r" /bin/sh \
        /bin/sh ./already-dead.sh

# positive control — a genuine orphan in the same census, so "nothing signalled" cannot be the
# signature of a fixture that simply produced no candidates.
mkpid "$S3" 43099 bash R 1 900
set_ids "$S3" 43099 '0::/system.slice/actions.runner.o-r.slot-f.service' "$SF/_work/o/r" /bin/bash \
        /bin/bash ./leaked.sh

run "$S3" "$T/state3" "$T/p3.sig" --apply --min-age 60 --term-grace 0
ck_rc 0 "$RC" "protections: --apply exits 0 (nothing protected survived because nothing protected was hit)"
for decoy in 43042 43043 43050 43051 43061 43071 43081 43082 43096 43097; do
    ck "$([ "$(pid_lines "$T/p3.sig" "$decoy")" = 0 ] && echo 0 || echo 1)" \
       "protections: decoy pid $decoy never appears in the signal log"
done
ck "$([ "$(pid_lines "$T/p3.sig" 43099)" = 2 ] && echo 0 || echo 1)" \
   "protections: the POSITIVE CONTROL (43099) was signalled TERM + KILL in the same pass"
ck "$([ "$(pid_lines "$T/p3.sig" 43095)" = 2 ] && echo 0 || echo 1)" \
   "protections: the orphan that PARENTS a protected admin process is still reaped (43095)"

# ═══════════════════════════════════════════════════════════════════════════════════════════════
# SCENARIO 4 — the fail-closed arms
# ═══════════════════════════════════════════════════════════════════════════════════════════════
printf '\nscenario 4: fail-closed arms\n'

# (a) a live Runner.Worker that belongs to no discovered slot, has no runner cgroup segment and a cwd
#     outside every slot: the census cannot name the busy slot, so it must refuse the whole run.
S4A="$T/p4a"; mkroot "$S4A"; init1 "$S4A"
mkdir -p "$T/nowhere/bin"
mkpid "$S4A" 44091 Runner.Worker R 1 900
set_ids "$S4A" 44091 '0::/system.slice/unrelated.service' "$T/nowhere" \
        "$T/nowhere/bin/Runner.Worker" "$T/nowhere/bin/Runner.Worker" --job orphan-of-nobody
run "$S4A" "$T/state4a" "$T/p4a.sig" --dry-run
ck_rc 3 "$RC" "fail-closed: an unplaceable live Runner.Worker refuses the census (exit 3)"
ck "$([ "$(any_records "$T/p4a.sig")" = 0 ] && echo 0 || echo 1)" \
   "fail-closed: a refused census signals nothing"

# (b) a survivor after SIGKILL — the hermetic seam that can reach this arm at all.
S4B="$T/p4b"; mkroot "$S4B"; init1 "$S4B"
SG="$THOME/actions-runner/slot-g"; mkslot "$SG"; mkunit o-r.slot-g "$SG"
mkpid "$S4B" 45092 bash R 1 900
set_ids "$S4B" 45092 '0::/system.slice/actions.runner.o-r.slot-g.service' "$SG/_work/o/r" /bin/bash \
        /bin/bash ./stubborn.sh
run "$S4B" "$T/state4b" "$T/p4b.sig" --apply --term-grace 0 --simulate-survivors 45092
ck_rc 4 "$RC" "fail-closed: a survivor after SIGKILL exits 4"

# (c) a proc root that does not exist: unreadable is a refusal, never an empty population.
run "$T/does-not-exist" "$T/state4c" "$T/p4c.sig" --dry-run
ck_rc 3 "$RC" "fail-closed: an unreadable --proc-root exits 3"

# ⛔ A RE-WALK THAT CANNOT BE TAKEN MUST NOT REPORT SUCCESS (review cycle 3, P1). The TERM wave has
# already been delivered by then, so a child respawned during `--term-grace` is running, was never
# signalled, and is not a "survivor" (that list only holds pids we delivered to). The pass therefore
# cannot certify anything: exit 3, `outcome=rewalk-failed`, and the note says so. This arm exists because
# the flag was first set on a LOCAL, which made the whole exit path inert while every other arm stayed
# green — an exit code nothing can execute is an exit code that rots.
printf '\nscenario 2b: a failed post-TERM re-walk is exit 3, never "reaped"\n'
S2B="$T/p2b"; mkroot "$S2B"; init1 "$S2B"
S2BSLOT="$THOME/actions-runner/slot2b"; mkslot "$S2BSLOT"; mkunit o-r.slot2b "$S2BSLOT"
mkpid "$S2B" 46031 bash R 1 900
set_ids "$S2B" 46031 '0::/system.slice/actions.runner.o-r.slot2b.service' "$S2BSLOT/_work/o/r" \
        /bin/bash /bin/bash ./leaky.sh
mkdir -p "$T/state2b"
run "$S2B" "$T/state2b" "$T/p2b.sig" --apply --term-grace 0 --simulate-rewalk-failure
ck_rc 3 "$RC" "re-walk: an uncountable post-TERM census exits 3 (not 0, and not 4)"
ck "$(case "$OUT" in *rewalk-failed*) echo 0 ;; *) echo 1 ;; esac)" \
   "re-walk: … and the outcome NAMES the arm, so the state line and --json carry it too"
ck "$(case "$OUT" in *"cannot certify the tree clean"*) echo 0 ;; *) echo 1 ;; esac)" \
   "re-walk: … and the note says what it could not certify"
ck "$([ "$(line_count "$T/state2b/runner-orphans-reap.log")" -ge 1 ] && echo 0 || echo 1)" \
   "re-walk: … while the state log still records the pass (a refusal is not a silence)"

# ═══════════════════════════════════════════════════════════════════════════════════════════════
# SCENARIO 5 — NESTED SLOTS: the slot a worker is filed under must not depend on hash order
# ═══════════════════════════════════════════════════════════════════════════════════════════════
# ⛔ THIS IS THE ARM THAT PINS A SAFETY PROPERTY, NOT AN IMPLEMENTATION DETAIL (#4428 review, P1).
# `STATIC_SLOT_GLOBS` deliberately discovers both `<root>*` and `<root>/*`, so a nested install
# (`actions-runner` plus `actions-runner/inner`) yields TWO slots that both CONTAIN a worker's binary.
# While `match_slot` returned "the first slot that contains this path" out of a SET, that answer came
# from hash iteration order — so the same fake `/proc` reaped or spared the same pid depending on
# `PYTHONHASHSEED` (measured: `0 root(s) … clean` on seeds 0/1/3, `1 root(s) … reaped` on seed 7).
# The mechanism is that a worker filed under the OUTER slot is invisible to `blocks_reap`, which would
# otherwise spare this root: a live worker that started BEFORE the candidate may be its ANCESTOR (a
# descendant cannot predate its ancestor), so that candidate must not be reaped.
# The assertion is on the DECISION and on SEED-INDEPENDENCE, never on how the match is computed.
printf '\nscenario 5: nested slots — the same tree must decide the same way on any hash seed\n'
S5="$T/p5"; mkroot "$S5"; init1 "$S5"
NEST="$T/nest"
OUTER="$NEST/actions-runner"; INNER="$OUTER/inner"
mkslot "$OUTER"; mkslot "$INNER"
mkunit o-r.outer "$OUTER"; mkunit o-r.inner "$INNER"
# A LIVE worker inside the INNER slot, started 950 s ago — i.e. BEFORE the root below.
mkpid "$S5" 51011 Runner.Worker R 1 950
set_ids "$S5" 51011 '0::/system.slice/actions.runner.o-r.inner.service' \
        "$INNER/_work/o/r" "$INNER/bin/Runner.Worker" "$INNER/bin/Runner.Worker" --job live
# A reparented process, 900 s old — it started AFTER that worker, so it may be its DESCENDANT: SPARED.
mkpid "$S5" 51012 bash R 1 900
set_ids "$S5" 51012 '0::/user.slice/user-1000.slice/session-9.scope' "$INNER/_work/o/r" /bin/bash \
        /bin/bash ./possible-child.sh
seed_run() { # seed_run <seed> -> sets RC
    PYTHONHASHSEED="$1" HOME="$THOME" PYTHONPATH="" "$PY" "$REAPER" --proc-root "$S5" \
        --unit-dir "$UNITS" --state-dir "$T/state5" --signal-log "$T/p5.sig" \
        --clock-ticks "$TICKS_PER_S" --dry-run >/dev/null 2>&1
    RC=$?
}
# ⛔ A SEED SWEEP, NOT THREE HAPPY SEEDS. Which slot a set yields first depends on the hash of BOTH
# strings AND on how many other slots the box contributes (a real runner host adds its own), so three
# fixed seeds can agree by luck and the arm would pass over the defect. 32 seeds makes the probability
# of that ~1e-10, and the failure line names every seed that flipped, so a red says what to look at.
s5_bad=0; s5_flipped=""
for s5_seed in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31; do
    seed_run "$s5_seed"
    [ "$RC" = 0 ] || { s5_bad=$((s5_bad + 1)); s5_flipped="$s5_flipped $s5_seed:$RC"; }
done
ck "$([ "$s5_bad" = 0 ] && echo 0 || echo 1)" \
   "nested slots: the INNER slot's live worker spares the root on all 32 hash seeds${s5_flipped:+ (FLIPPED on:$s5_flipped)}"

# ═══════════════════════════════════════════════════════════════════════════════════════════════
printf '\ninstaller: universal runner defaults and containment\n'
INSTALLER="$HERE/install-runner-orphan-reaper.sh"
TEMPLATES="$HERE/../templates/systemd"
BASELINE=05-restart-and-memory-default.conf
CONTAINMENT=20-orphan-containment.conf
DEFAULT_TEMPLATE="$TEMPLATES/actions-runner-restart-memory-default.conf"
CONTAINMENT_TEMPLATE="$TEMPLATES/actions-runner-dropin.conf"
INSTALL_UNITS="$T/install-units"
mkdir -p "$INSTALL_UNITS"
RUNNER_UNITS=(
    actions.runner.daniel-ospina-agent-infra.cell.service
    actions.runner.daniel-ospina-tortoise.cell.service
    actions.runner.premise-labs-gtm-suite.cell.service
)
OVERRIDES=(10-restart-and-memory.conf runner.conf restart-on-failure.conf)
for unit in "${RUNNER_UNITS[@]}"; do
    printf '[Service]\nUser=cmux\n' >"$INSTALL_UNITS/$unit"
    mkdir -p "$INSTALL_UNITS/$unit.d"
    for override in "${OVERRIDES[@]}"; do
        printf '[Service]\nRestartSec=45s\n# %s\n' "$override" >"$T/$override"
        cp "$T/$override" "$INSTALL_UNITS/$unit.d/$override"
    done
done

cat >"$T/veto" <<'EOF'
#!/usr/bin/env bash
if [ "$#" -eq 3 ] && [ "$1" = "--unit-veto" ] &&
    [ "${2##*/}" = "05-restart-and-memory-default.conf" ] &&
    [ "$3" = "05-restart-and-memory-default.conf" ]; then
    if [ "${REJECT_BASELINE:-0}" = "1" ]; then
        printf 'fixture rejected the baseline\n' >&2
        exit 1
    fi
fi
exec bash "$REAL_GATE_POLICY" "$@"
EOF

run_installer() {
    ELDATO_PLATFORM=Linux SYSTEMD_UNIT_DIR="$INSTALL_UNITS" SYSTEMCTL=true \
        TEMPLATES_DIR="$TEMPLATES" GP_GUARD="$T/veto" \
        REAL_GATE_POLICY="$HERE/orchestrator-harness/gate-policy.sh" \
        bash "$INSTALLER" "$@"
}

rc=0
OUT="$(REJECT_BASELINE=1 run_installer --apply-dropins 2>&1)" || rc=$?
veto_rc=1
case "$rc:$OUT" in
    1:*"fixture rejected the baseline"*) veto_rc=0 ;;
esac
for unit in "${RUNNER_UNITS[@]}"; do
    if [ -e "$INSTALL_UNITS/$unit.d/$BASELINE" ] || [ -e "$INSTALL_UNITS/$unit.d/$CONTAINMENT" ]; then
        veto_rc=1
    fi
done
ck "$veto_rc" "baseline unit veto refuses before writing either drop-in"

rc=0
run_installer --apply-dropins || rc=$?
ck_rc 0 "$rc" "apply drop-ins across repositories"
for unit in "${RUNNER_UNITS[@]}"; do
    rc=0
    cmp -s "$DEFAULT_TEMPLATE" "$INSTALL_UNITS/$unit.d/$BASELINE" &&
        cmp -s "$CONTAINMENT_TEMPLATE" "$INSTALL_UNITS/$unit.d/$CONTAINMENT" || rc=$?
    ck "$rc" "both drop-ins installed byte-for-byte for $unit"
done

keys() { sed -n 's/^\([[:alpha:]][[:alnum:]]*\)=.*/\1/p' "$1" | LC_ALL=C sort -u; }
base_keys="$(keys "$DEFAULT_TEMPLATE")"
cont_keys="$(keys "$CONTAINMENT_TEMPLATE")"
overlap="$(LC_ALL=C comm -12 <(printf '%s\n' "$base_keys") <(printf '%s\n' "$cont_keys"))"
first="$(printf '%s\n' "$BASELINE" "${OVERRIDES[@]}" "$CONTAINMENT" | LC_ALL=C sort | sed -n '1p')"
rc=0
[ -n "$base_keys" ] && [ -n "$cont_keys" ] && [ -z "$overlap" ] && [ "$first" = "$BASELINE" ] || rc=$?
ck "$rc" "baseline keys are non-empty, disjoint from containment, and baseline sorts before all overrides"

rc=0
run_installer --uninstall --remove-dropins || rc=$?
ck_rc 0 "$rc" "uninstall with drop-in removal"
rc=0
for unit in "${RUNNER_UNITS[@]}"; do
    ddir="$INSTALL_UNITS/$unit.d"
    [ ! -e "$ddir/$BASELINE" ] && [ ! -e "$ddir/$CONTAINMENT" ] || rc=1
    for override in "${OVERRIDES[@]}"; do
        cmp -s "$T/$override" "$ddir/$override" || rc=1
    done
done
ck "$rc" "uninstall removes both managed files and preserves operator drop-ins byte-for-byte"

# Farm-only fallback: --apply-dropins --unit with TEMPLATES_DIR pointing to an empty dir
# (mirrors runner_autoscale.py enable_unit() when AGENT_INFRA_PATH/TEMPLATES_DIR is absent).
EMPTY_TEMPLATES="$T/empty-templates"
mkdir -p "$EMPTY_TEMPLATES"
FARM_UNIT="${RUNNER_UNITS[0]}"
rc=0
FARM_OUT="$(ELDATO_PLATFORM=Linux SYSTEMD_UNIT_DIR="$INSTALL_UNITS" SYSTEMCTL=true \
    TEMPLATES_DIR="$EMPTY_TEMPLATES" GP_GUARD="$T/veto" \
    REAL_GATE_POLICY="$HERE/orchestrator-harness/gate-policy.sh" \
    bash "$INSTALLER" --apply-dropins --no-reload --unit "$FARM_UNIT" 2>&1)" || rc=$?
ck_rc 0 "$rc" "farm-only --apply-dropins --unit succeeds without template files"
rc=0
cmp -s "$DEFAULT_TEMPLATE" "$INSTALL_UNITS/$FARM_UNIT.d/$BASELINE" || rc=$?
ck "$rc" "farm-only embedded baseline matches template byte-for-byte"
rc=0
case "$FARM_OUT" in
    *"$BASELINE was sourced from the EMBEDDED copy"*"$CONTAINMENT was sourced from the EMBEDDED copy"*) ;;
    *) rc=1 ;;
esac
ck "$rc" "farm-only --apply-dropins reports embedded fallback for both drop-ins"

# --status checks 05-restart-and-memory-default.conf (present -> rc=0, missing -> rc=1)
run_installer --apply-dropins >/dev/null
cat >"$T/systemctl-status" <<'EOF'
#!/usr/bin/env bash
case "$1:$2:$3:$4" in
    show:-p:ControlGroup:--value) printf '/pi-runners.slice/actions.runner.service\n' ;;
    show:-p:ActiveState:--value) printf 'active\n' ;;
    show:-p:SubState:--value) printf 'running\n' ;;
    show:-p:Result:--value) printf 'success\n' ;;
    is-enabled:*) printf 'enabled\n' ;;
    is-active:*) printf 'active\n' ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$T/systemctl-status"
rc=0
STATUS_OK="$(ELDATO_PLATFORM=Linux SYSTEMD_UNIT_DIR="$INSTALL_UNITS" SYSTEMCTL="$T/systemctl-status" \
    TEMPLATES_DIR="$TEMPLATES" GP_GUARD="$T/veto" \
    REAL_GATE_POLICY="$HERE/orchestrator-harness/gate-policy.sh" \
    bash "$INSTALLER" --status 2>&1)" || rc=$?
ck_rc 0 "$rc" "status returns 0 when both drop-ins are present and units are in-slice"
rc=0
case "$STATUS_OK" in
    *"$BASELINE=present"*) ;;
    *) rc=1 ;;
esac
ck "$rc" "status reports baseline present"

rm -f "$INSTALL_UNITS/$FARM_UNIT.d/$BASELINE"
rc=0
STATUS_MISS="$(ELDATO_PLATFORM=Linux SYSTEMD_UNIT_DIR="$INSTALL_UNITS" SYSTEMCTL="$T/systemctl-status" \
    TEMPLATES_DIR="$TEMPLATES" GP_GUARD="$T/veto" \
    REAL_GATE_POLICY="$HERE/orchestrator-harness/gate-policy.sh" \
    bash "$INSTALLER" --status 2>&1)" || rc=$?
ck_rc 1 "$rc" "status returns 1 when baseline drop-in is missing"
rc=0
case "$STATUS_MISS" in
    *"$BASELINE=absent"*"$BASELINE is MISSING"*) ;;
    *) rc=1 ;;
esac
ck "$rc" "status prints baseline absent before missing-baseline error"

# --install --dry-run renders 05-restart-and-memory-default.conf
rc=0
DRY_OUT="$(ELDATO_PLATFORM=Linux SYSTEMD_UNIT_DIR="$INSTALL_UNITS" SYSTEMCTL=true \
    TEMPLATES_DIR="$TEMPLATES" GP_GUARD="$T/veto" \
    REAL_GATE_POLICY="$HERE/orchestrator-harness/gate-policy.sh" \
    ELDATO_STATE_DIR="$T/state" \
    bash "$INSTALLER" --dry-run 2>&1)" || rc=$?
ck_rc 0 "$rc" "install --dry-run exits 0"
rc=0
case "$DRY_OUT" in
    *"--- $BASELINE ---"*"MemoryMax=8G"*) ;;
    *) rc=1 ;;
esac
ck "$rc" "install --dry-run renders baseline drop-in"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
# ⛔ NEVER A VACUOUS PASS: a run in which no assertion executed reports success for nothing.
if [ "$(( PASS + FAIL ))" -eq 0 ]; then
    printf 'bad  0 assertions ran — an empty suite is not a green one\n'
    exit 1
fi
[ "$FAIL" -eq 0 ] || exit 1
exit 0
