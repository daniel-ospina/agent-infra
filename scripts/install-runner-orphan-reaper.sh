#!/usr/bin/env bash
# portability: linux-only Linux systemd/cgroup v2 runner cleanup (agent-infra#4428)
# install-runner-orphan-reaper.sh — install the CONTAINMENT + REAPER layer for `actions/runner`
# orphans on a Linux systemd box (agent-infra#4428).
#
# ⛔ LINUX-ONLY, AND IT SAYS SO BY REFUSING. This installer is the Linux half of the fix and the
# only half. The defect it answers is `actions/runner`'s own `svc.sh` writing `KillMode=process` and
# `TimeoutStopSec=5min` into a SYSTEMD unit, then `Runner.Listener` SIGKILLing `Runner.Worker` on a
# cancellation timeout (`exit 137`) so the worker's own `RUNNER_TRACKING_ID` sweep never runs and the
# job's descendants re-parent to PID 1. MEASURED: those orphans survived unit stop/OOM for 7–16 days
# at ~50% of a core each on boxes whose `systemctl --failed` was clean. There is no launchd analogue
# to install, so on a real `Darwin` host this script REFUSES with a named reason (exit 1) rather
# than printing a cheerful summary over nothing: a silent no-op that reads as success is the one
# failure a Mac must never get from a Linux installer. `ELDATO_PLATFORM` is the seam the suites use
# to RENDER these artifacts on any host — it does not make a Mac installable.
#
# ── WHAT IT INSTALLS ─────────────────────────────────────────────────────────────────────────
#   eldato-runner-orphans.service + .timer   the periodic `/proc` census + reap, every 5 minutes
#   pi-runners.slice                        ONE CPU/memory ceiling for every runner unit
#   05-restart-and-memory-default.conf        restart and memory defaults for each runner
#   20-orphan-containment.conf               a DROP-IN on each `actions.runner.*.service`
#
# The containment, slice, and reaper are one design and none is sufficient alone. The drop-in is the CONTAINMENT (it changes
# what happens on the NEXT stop, so nothing leaks); the slice is the CEILING (so a leaked or live job
# cannot starve the host or the peer `pi` lanes); the timer is the MOP (it collects what already
# leaked before the containment was in force — and what still leaks through a path nobody finds).
# Installing only the timer leaves the tap running; installing only the drop-in leaves every orphan
# of the last 16 days in place.
#
# ── WHY THE DROP-IN IS A SEPARATE `20-` FILE AND NEVER MERGED INTO THE `10-*` ONES ───────────
# `<unit>.service.d/` is a PRIORITY-ORDERED directory that several artifacts write into, and a later
# file silently wins. The recorded contract (stated in full at the top of
# `templates/systemd/actions-runner-dropin.conf`) is DISJOINT KEY SETS:
#   `10-restart-and-memory.conf` (owned by `tortoise`'s `tools/install-ci-runner-x64.sh`) owns
#     `Restart=`, `RestartSec=`, `MemoryMax=`   — `10-*` parity is `tortoise#15861`'s business.
#   `10-tmpdir.conf` (owned by a box's bring-up where it exists) owns `Environment=TMPDIR=`.
#   THIS file owns `Slice=`, `KillMode=`, `TimeoutStopSec=` and nothing else.
# The `05-` baseline supplies defaults for restart and memory where operators have no overrides.
# So `20-` is lexically later and wins for its three keys, and it CANNOT silently override a `10-*`
# policy because it declares no key a `10-*` file declares. Merging the two would create exactly one
# artifact that owns both sets — and then the next writer of either cannot change one without
# unknowingly changing the other, with nothing on the box to say so.
#
# ── THE THREE MODES, AND WHY "PREVIEW" IS NOT "DISARM" ──────────────────────────────────────
# Deletion tools in this repo ship DISARMED and arming is a separate, dated, reversible owner step
# (#1678). This one is ARMED because it was owner-authorized on #4428, and the arming lives in the
# ARTIFACT (`--apply`), not in an environment default:
#   --install      (default intent) renders `--apply`, `SuccessExitStatus=0`. ARMED.
#   --report-only  renders `--dry-run`, `SuccessExitStatus=0 5`, and INSTALLS it. This is the
#                  documented REVERSAL of the arming decision — one verb, no hand-edit of an
#                  installed file that the next bring-up would silently revert.
#   --dry-run      renders and PRINTS every artifact and installs NOTHING. It is a PREVIEW, not a
#                  disarm: an operator who reads "--dry-run" as "disarm this box" would get exit 0
#                  and an unchanged, still-armed timer. (The disk reaper's header records the same
#                  confusion as a measured false PASS; naming it is cheaper than re-learning it.)
#                  Its only writes are into a self-removed `mktemp -d`, because the gate-policy veto
#                  below takes a FILE and a preview must not show what an install would refuse.
#
# ── INSTALL TARGET: SYSTEM ONLY, AND HOW IT REFUSES ────────────────────────────────────────
# `SYSTEMD_UNIT_DIR` override (tests) → a SYSTEM unit via passwordless sudo (`/etc/systemd/system`)
# → a NAMED REFUSAL. ⛔ IT NEVER FALLS BACK TO `--user`. A user manager cannot own
# `actions.runner.*.service`: those are SYSTEM units written by `actions/runner`'s own `svc.sh`, so a
# user-scope install would write a drop-in into a directory systemd never consults for that unit and
# a timer that fires usefully-nothing — an INERT ENFORCER that reports green. The refusal names that.
#
# ── WHAT IT REFUSES, AND THE MEASURED FAILURE EACH REFUSAL PREVENTS ────────────────────────
#   * a rendered value that is not ABSOLUTE — systemd resolves ExecStart against the unit's working
#     directory, not this shell's, so a relative path is a permanent 127 while `list-timers` shows
#     the job healthy;
#   * a rendered value inside `mktemp` SCRATCH — MEASURED (2026-10-18, pi-cell-2/-3): an installer
#     invoked with HOME=/tmp/tmp.XXXX/bg/home wrote a unit pointing into a directory deleted before
#     the first tick. Every pass exited 127 for hours while the timer read "scheduled"; the disks sat
#     at 94–96%. `init=…/127` is invisible to a timer listing, which is why the INSTALLER is the only
#     place that can see it. The test is a `mktemp` SHAPE and not "/tmp": a cell legitimately runs
#     with HOME=/tmp/cell-home and repos under /tmp.
#   * a rendered value containing a BACKSLASH — the renderer is `sed`, where a backslash is an
#     escape: `s|{{HOME}}|/tmp/a\b|` renders `/tmp/ab`, exits 0, leaves no `{{` for the post-render
#     guard to catch, and points the unit at a path that does not exist;
#   * `%` in a rendered value — systemd expands `%`-specifiers (`%h`, `%i`, `%n`) inside
#     `Environment=` and `ExecStart=`, so `100%done` becomes something else entirely;
#   * WHITESPACE in a rendered value — systemd splits unquoted `Environment=`/`ExecStart=` values, so
#     `HOME=…/my home` renders a unit that cannot run;
#   * an interpreter older than 3.12 — the reaper refuses itself (exit 78), so the unit would be red
#     on every tick for a reason this installer already knew;
#   * a reaper or interpreter path that is not a readable regular FILE, or is not what the installed
#     `ExecStart` ends up naming — the measured "installed but 127s every tick" shape;
#   * a `--runner-user` the reaper cannot act for: if a LIVE `Runner.Worker`/`Runner.Listener` runs as
#     a different uid, a reaper running as this one answers EPERM every five minutes;
#   * a rendered unit/service/plist carrying a GATE-BYPASS environment entry — `gate-policy.sh
#     --unit-veto` is run on the service, timer, and both drop-ins before anything is installed
#     (agent-infra#4002: a scheduled job that hands the hatch to every process it spawns defeats
#     #2319/#623 for ever and no spawned lane can un-inherit it). A veto (rc 1) OR an ungradable
#     (rc 2) is a refusal — an ungraded artifact is not a clean one;
#   * a box with no scheduler it can use — a LOUD failure naming the attempt, never a silent no-op.
#
# ── SLICE SIZING: WHAT THE NUMBERS MEAN, AND WHY THEY RESERVE HEADROOM ─────────────────────
# `CPUQuota=` is per-CORE, not per-cent: `600%` is SIX cores, not six times one core's worth
# (systemd.resource-control(5): "a value of 500% means 5 CPUs"). The installer derives it from `nproc`
# and deliberately does NOT hand the runners the whole box:
#     nproc <= 4   ->  max(100, nproc*100 - 50)     i.e. HALF A CORE held back
#     nproc  > 4   ->  max(100, nproc*75)           i.e. 25% of the box held back
# The reservation is the point, and the 4-core case is the sharp one: that is the box where the
# supervisor, the controller tick and the peer `pi` lanes have the least to share, so a runner that
# takes every core makes a box with capacity stop landing work — a failure that presents as a GitHub
# or network problem and is neither.
# `MemoryHigh=` is 65% of `MemTotal:` (floor 1024M), `MemoryMax=` is 80% (floor 1536M), and
# `MemorySwapMax=2G` bounds the swap the wall would otherwise push the box into. `MemoryHigh` <=
# `MemoryMax` is VALIDATED numerically (the `M`/`G` suffix is parsed back to MB), because systemd
# rejects the inverted pair and the whole slice would fail to load. There is NO upper clamp against
# `MemTotal:` — a value above RAM is a loud WARNING, not a refusal, because it disables the wall
# rather than the box.
#
# Usage:
#   install-runner-orphan-reaper.sh [--install] [--dry-run] [--report-only]
#                                   [--runner-user <user>]
#                                   [--apply-dropins [--unit <actions.runner.*.service>] [--no-reload]]
#                                   [--status] [--uninstall [--remove-dropins]] [--help]
#
# Env seams (tests and unusual boxes; every one of them is a VALUE, never a mode):
#   TEMPLATES_DIR               systemd template dir (default: this checkout's templates/systemd)
#   SYSTEMD_UNIT_DIR            install dir OVERRIDE (tests: a temp dir + a fake SYSTEMCTL). It also
#                               SKIPS the scratch heuristic — and ONLY that; existence, absoluteness,
#                               whitespace, backslash and `%` are still enforced.
#   SYSTEMCTL                   the `systemctl` to call (tests: a shim; default `sudo -n systemctl`)
#   SUDO                        the sudo driver. `${SUDO+x}` semantics: UNSET means "probe with
#                               `sudo -n`"; SET TO EMPTY means "no sudo at all" and must NOT fall back
#                               to `sudo -n` (a `:-` default made that branch unreachable).
#   PYTHON                      a pinned interpreter. ⛔ A PIN THAT FAILS THE >= 3.12 PROBE IS A
#                               REFUSAL, never silently replaced by another interpreter — an operator
#                               who pinned a venv to get a specific module set would otherwise get
#                               neither their interpreter nor an error.
#   REAPER                      the reaper's absolute path (default: the farmed copy under
#                               `<cell home>/.pi/agent/scripts`, else this checkout's `scripts/`)
#   RUNNER_ORPHANS_STATE_DIR    the census/log dir the unit exports (default: `$HOME/.pi/agent/state`
#                               for the invoking user, `/var/lib/eldato-runner-orphans` for any other)
#   RUNNER_ORPHANS_CPU_QUOTA    override the rendered `CPUQuota=` (default: derived from `nproc`)
#   RUNNER_ORPHANS_MEMORY_HIGH  override the rendered `MemoryHigh=` (default: 65% of `MemTotal:`)
#   RUNNER_ORPHANS_MEMORY_MAX   override the rendered `MemoryMax=` (default: 80% of `MemTotal:`)
#   RUNNER_ORPHANS_MEMORY_SWAP_MAX  override the rendered `MemorySwapMax=` (default `2G`)
#   CELL_HOME                   the cell's ONE home (default: DERIVED — scripts/lib/cell-home.sh)
#   GP_GUARD                    the gate-policy.sh to vet a rendered artifact with. Resolved from
#                               ${AGENT_INFRA_PATH}, $INFRA_ROOT, $SELF_DIR/orchestrator-harness/ and
#                               ${CELL_HOME}/.pi/agent/scripts/orchestrator-harness/ — NEVER from a
#                               hardcoded absolute path, because a fixture at a literal path would
#                               supply its own grader. A missing judge REFUSES (an unvetted artifact is
#                               not a clean one).
#   AGENT_INFRA_PATH            a checkout to resolve `templates/`, `scripts/lib/` and the judge from
#   ELDATO_PLATFORM             override `uname -s`. Tests render on a non-Linux host with it; a real
#                               `Darwin` value REFUSES to install, which is the pairing stated above.
#
# Exit codes: 0 ok · 1 failure (named) · 2 usage · 78 no self path (see below).
set -uo pipefail

# ── the self path, and why an empty one is a refusal and not a fallback ─────────────────────
# ⛔ A PIPED START HAS NO `BASH_SOURCE` AND ITS `$0` IS LITERALLY `bash` (lib/cell-home.sh
# §CONSUMERS, agent-infra#3453). `dirname "${BASH_SOURCE[0]:-$0}"` would then answer `.`, every
# `lib/` candidate would resolve to `$PWD/lib/…`, and this installer would SOURCE CODE FROM A
# DIRECTORY IT DOES NOT OWN. The self path counts only when it NAMES THE FILE BEING EXECUTED.
_SELF="${BASH_SOURCE[0]:-}"; [ -f "$_SELF" ] || _SELF=""
SELF_DIR=""
if [ -n "$_SELF" ]; then SELF_DIR="$(cd "$(dirname "$_SELF")" 2>/dev/null && pwd -P)"; fi
PROG="install-runner-orphan-reaper.sh"
[ -n "$_SELF" ] && PROG="${_SELF##*/}"

# INFRA_ROOT — the checkout this installer lives in, when it lives in one. A FARMED copy has no
# `../templates`, which is why every ladder below has more than one arm.
INFRA_ROOT=""
if [ -n "$SELF_DIR" ]; then
    _root_cand="$(cd "$SELF_DIR/.." 2>/dev/null && pwd -P)" && INFRA_ROOT="$_root_cand"
fi

log_line() { printf '%s\n' "$*"; }
err() { printf '%s: %s\n' "$PROG" "$*" >&2; }

# help_text — print the header comments. The range is DERIVED from the `set -uo pipefail` line, never
# a hand-maintained constant: a constant silently truncated the header whenever a line was added to
# it (the disk reaper's installer records that measurement). There is deliberately NO magic-range
# fallback — when the derivation fails, a constant range reinstates exactly the truncation.
help_text() {
    local src="" n=""
    src="${_SELF:-$0}"
    n="$(grep -n '^set -uo pipefail' "$src" 2>/dev/null | head -1 | cut -d: -f1)"
    if [ -z "$n" ]; then
        err "cannot derive the help range (invoke this FILE, not a pipe: 'bash ${PROG} --help')"
        return 2
    fi
    sed -n "2,$(( n - 1 ))p" "$src" | sed 's/^# \{0,1\}//'
}
usage() { help_text; exit 2; }

# `--help` BEFORE any library resolution: an operator asking what this does must not be told that a
# `.py` dependency is missing. Every other verb needs the libs, so the pipe check comes next.
for _a in "$@"; do
    case "$_a" in
        --help|-h) help_text; exit $? ;;
    esac
done
if [ $# -eq 0 ]; then usage; fi

if [ -z "$_SELF" ]; then
    err "REFUSING: this installer is being run from a PIPE (BASH_SOURCE names no file)."
    err "Its lib/ siblings (cell-home.sh, systemd-unit-parse.sh) resolve only from the script's OWN"
    err "directory, and sourcing them from \$PWD would execute code from a directory this installer"
    err "does not own (agent-infra#3453). Write it to a file and run that:"
    err "  bash ./${PROG} --help"
    exit 78
fi

# ── the two libraries, resolved by a ladder, FATAL when missing ─────────────────────────────
# ⛔ A MISSING LIBRARY IS FATAL, NOT A WARNING. Without `cell-home.sh` this installer would invent a
# home (the defect that file exists to remove: a cell's units disagreeing about which home a process
# gets, which produced a 17-lane wave with 0 landings). Without `systemd-unit-parse.sh` the read-back
# below would compare empty strings and CERTIFY an artifact nothing read — the exact false PASS the
# read-back exists to remove. `set -uo pipefail` has no `-e`, so both are handled explicitly.
CELL_HOME_LIB=""
SYSTEMD_UNIT_PARSE_LIB=""
for _cand in "$SELF_DIR/lib/cell-home.sh" \
             "${AGENT_INFRA_PATH:-}/scripts/lib/cell-home.sh" \
             "$INFRA_ROOT/scripts/lib/cell-home.sh" \
             "${CELL_HOME:-}/.pi/agent/scripts/lib/cell-home.sh"; do
    [ -n "$_cand" ] || continue
    [ -r "$_cand" ] && { CELL_HOME_LIB="$_cand"; break; }
done
if [ -z "$CELL_HOME_LIB" ]; then
    err "REFUSING: scripts/lib/cell-home.sh was not found. Looked at:"
    err "  $SELF_DIR/lib/cell-home.sh"
    err "  \${AGENT_INFRA_PATH}/scripts/lib/cell-home.sh  (AGENT_INFRA_PATH=${AGENT_INFRA_PATH:-<unset>})"
    err "  $INFRA_ROOT/scripts/lib/cell-home.sh"
    err "  \${CELL_HOME}/.pi/agent/scripts/lib/cell-home.sh"
    err "Without it this installer would INVENT a home, which is the two-home defect agent-infra#3453"
    err "exists to remove. Farm it (pi-bootstrap/setup.sh) or point AGENT_INFRA_PATH at a checkout."
    exit 1
fi
# shellcheck source=scripts/lib/cell-home.sh
. "$CELL_HOME_LIB"
command -v cell_home_resolve >/dev/null 2>&1 || { err "REFUSING: $CELL_HOME_LIB did not define cell_home_resolve"; exit 1; }
CELL_HOME="$(cell_home_resolve)"
case "$CELL_HOME" in
    /?*) : ;;
    *) err "REFUSING: the resolved cell home is empty or names the filesystem root — this installer renders it into units (agent-infra#3453)"; exit 1 ;;
esac

for _cand in "$SELF_DIR/lib/systemd-unit-parse.sh" \
             "${AGENT_INFRA_PATH:-}/scripts/lib/systemd-unit-parse.sh" \
             "$INFRA_ROOT/scripts/lib/systemd-unit-parse.sh" \
             "${CELL_HOME}/.pi/agent/scripts/lib/systemd-unit-parse.sh"; do
    [ -n "$_cand" ] || continue
    [ -r "$_cand" ] && { SYSTEMD_UNIT_PARSE_LIB="$_cand"; break; }
done
if [ -z "$SYSTEMD_UNIT_PARSE_LIB" ]; then
    err "REFUSING: scripts/lib/systemd-unit-parse.sh was not found. Looked at:"
    err "  $SELF_DIR/lib/systemd-unit-parse.sh"
    err "  \${AGENT_INFRA_PATH}/scripts/lib/systemd-unit-parse.sh  (AGENT_INFRA_PATH=${AGENT_INFRA_PATH:-<unset>})"
    err "  $INFRA_ROOT/scripts/lib/systemd-unit-parse.sh"
    err "  ${CELL_HOME}/.pi/agent/scripts/lib/systemd-unit-parse.sh"
    err "It is the ONE definition of how systemd reads a unit, and the install read-back below refuses"
    err "rather than certifying an artifact nothing parsed."
    exit 1
fi
# shellcheck source=scripts/lib/systemd-unit-parse.sh
. "$SYSTEMD_UNIT_PARSE_LIB"
for _fn in normalize_unit_lines effective_execstarts effective_env env_compile_hazards unit_text_effective; do
    command -v "$_fn" >/dev/null 2>&1 || { err "REFUSING: $SYSTEMD_UNIT_PARSE_LIB did not define $_fn"; exit 1; }
done

# ── templates, by a multi-candidate ladder (first existing wins) ────────────────────────────
# Templates are NOT farmed (only scripts are), so a farmed copy of this installer must be able to
# find them in the checkout that installed the layer. The failure names EVERY candidate, because a
# refusal that says "templates missing" without saying where it looked is a dead end.
TEMPLATES_DIR="${TEMPLATES_DIR:-}"
if [ -z "$TEMPLATES_DIR" ]; then
    for _cand in "${AGENT_INFRA_PATH:-}/templates/systemd" \
                 "$INFRA_ROOT/templates/systemd" \
                 "$SELF_DIR/../templates/systemd"; do
        [ -n "$_cand" ] || continue
        [ -d "$_cand" ] && { TEMPLATES_DIR="$_cand"; break; }
    done
fi

# ── the judge, resolved the same way, and NEVER by spelling an absolute path ────────────────
# ⛔ A HARDCODED PATH TO `gate-policy.sh` IS ITSELF A GATE BYPASS: a fixture (or a worktree under
# test) can put its own copy at the literal path, and then the thing being graded supplies its own
# grader. So the candidates are all DERIVED from seams an operator already controls, and the resolved
# path is reported. A missing judge is a REFUSAL on every write path — an unvetted artifact is not a
# clean one (agent-infra#4002).
GP_GUARD="${GP_GUARD:-}"
if [ -z "$GP_GUARD" ]; then
    for _cand in "${AGENT_INFRA_PATH:-}/scripts/orchestrator-harness/gate-policy.sh" \
                 "$INFRA_ROOT/scripts/orchestrator-harness/gate-policy.sh" \
                 "$SELF_DIR/orchestrator-harness/gate-policy.sh" \
                 "${CELL_HOME}/.pi/agent/scripts/orchestrator-harness/gate-policy.sh"; do
        [ -n "$_cand" ] || continue
        [ -f "$_cand" ] && { GP_GUARD="$_cand"; break; }
    done
fi

# ── defaults ───────────────────────────────────────────────────────────────────────────────
UNIT_NAME="eldato-runner-orphans"
SLICE_NAME="pi-runners"
DROPIN_NAME="20-orphan-containment.conf"
BASELINE_NAME="05-restart-and-memory-default.conf"
DROPIN_NAMES=("$BASELINE_NAME" "$DROPIN_NAME")
MODE="install"
DRY_RUN=0
REPORT_ONLY=0
NO_RELOAD=0
REMOVE_DROPINS=0
ONLY_UNIT=""
RUN_USER="$(id -un)"
RUN_USER_SET=0
# {{MODE_FLAG}} — the arming decision, in ONE place. `--apply` is the recorded owner authorization
# on #4428; `--report-only` flips it to `--dry-run` in the ARTIFACT.
MODE_FLAG="--apply"
# {{MODE_SUCCESS_EXIT}} — the rendered `SuccessExitStatus`. MODE-dependent because the codes mean
# different things: an ARMED pass does not exit 5, while a `--report-only` pass exits 5 for "here is
# the work I would do", which IS its whole job. Rendering one hard-coded set for both is how a
# "succeeding" reaper sits on a box that is still leaking (see the unit template's exit table).
MODE_SUCCESS_EXIT="0"
PLATFORM="${ELDATO_PLATFORM:-$(uname -s 2>/dev/null || printf 'unknown')}"
# The rendered PATH is the invoking PATH: the reaper needs nothing exotic, and a pinned PATH that
# omitted the operator's own interpreter directory is how a unit 203/EXECs on a box whose `python3`
# is under `/usr/local/bin`.
RENDER_PATH="${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
TABLE_HINT="/var/lib/eldato-runner-orphans"
# Initialised here, not first-set inside a function: `set -u` turns an unset read into an abort with no
# message, which is the least useful failure this script could have.
RUN_UID=""
RUN_GID=""
NPROC=""
MEM_TOTAL_MB=""
PYTHON_PIN=""
SERVICE_HOME=""
STATE_DIR=""
# ⛔ `:-` AND NOT A BARE `""`: these two ARE environment seams, and assigning "" here would CLOBBER
# the operator's pin before resolve_python/resolve_reaper ever read it — measured while writing this
# file (a pinned `PYTHON=/bin/false` was silently replaced by a discovered interpreter, which is the
# exact silently-substituted-pin defect the pin rules exist to prevent).
PYTHON="${PYTHON:-}"
REAPER="${REAPER:-}"

# ── argument parsing ──────────────────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
    case "$1" in
        --install)        MODE="install" ;;
        --dry-run)        DRY_RUN=1 ;;
        --report-only)    MODE="install"; REPORT_ONLY=1; MODE_FLAG="--dry-run"; MODE_SUCCESS_EXIT="0 5" ;;
        --apply-dropins)  MODE="dropins" ;;
        --status)         MODE="status" ;;
        --uninstall)      MODE="uninstall" ;;
        --remove-dropins) REMOVE_DROPINS=1 ;;
        --no-reload)      NO_RELOAD=1 ;;
        --runner-user)
            [ $# -ge 2 ] || { err "--runner-user needs a value"; usage; }
            RUN_USER="$2"; RUN_USER_SET=1; shift ;;
        --runner-user=*)  RUN_USER="${1#*=}"; RUN_USER_SET=1 ;;
        --unit)
            [ $# -ge 2 ] || { err "--unit needs a value"; usage; }
            ONLY_UNIT="$2"; shift ;;
        --unit=*)         ONLY_UNIT="${1#*=}" ;;
        --help|-h)        help_text; exit $? ;;
        *) err "unknown argument '$1'"; usage ;;
    esac
    shift
done
# ⛔ `--remove-dropins` AND `--no-reload` ARE VERB-MODIFIERS, NOT VERBS. Accepting them silently
# alongside `--install` would install nothing and report success — so they are only honoured where
# they mean something, and named anywhere else.
if [ "$MODE" != "dropins" ] && [ "$MODE" != "uninstall" ]; then
    [ "$NO_RELOAD" = "1" ] && { err "REFUSING: --no-reload belongs to --apply-dropins, not to --$MODE"; exit 2; }
    [ "$REMOVE_DROPINS" = "1" ] && { err "REFUSING: --remove-dropins belongs to --uninstall, not to --$MODE"; exit 2; }
fi
if [ "$MODE" = "dropins" ]; then
    [ "$REMOVE_DROPINS" = "1" ] && { err "REFUSING: --remove-dropins belongs to --uninstall, not to --apply-dropins"; exit 2; }
    [ "$RUN_USER_SET" = "1" ] && { err "REFUSING: --runner-user does not apply to --apply-dropins (the drop-in declares no User=)"; exit 2; }
fi
if [ "$MODE" = "uninstall" ] && [ "$NO_RELOAD" = "1" ]; then
    err "REFUSING: --no-reload belongs to --apply-dropins"; exit 2
fi

# ── rendered-value guards ─────────────────────────────────────────────────────────────────
# A path systemd can actually execute. systemd resolves a relative ExecStart argument against the
# UNIT's working directory (not this installer's cwd), so `ExecStart="python3" "scripts/x.py"` is a
# permanent 127 even though it resolves fine HERE — and `[ -f ]` cannot tell the difference.
is_absolute_path() { case "$1" in /*) return 0 ;; *) return 1 ;; esac; }

# A genuine systemd unit directory. If the "test" override names one of these it is pointing at the
# real thing and must NOT inherit the override's scratch-friendly bypass.
is_real_systemd_dir() {
    case "$(printf '%s' "${1:-}" | tr -s '/')" in
        /etc/systemd*|/usr/lib/systemd*|/lib/systemd*|/run/systemd*) return 0 ;;
    esac
    return 1
}

# ── refuse to render from transient scratch space ─────────────────────────────────────────
# MEASURED FAILURE (2026-10-18, pi-cell-2 and pi-cell-3). An installer invoked with
# HOME=/tmp/tmp.XXXX/bg/home and no SYSTEMD_UNIT_DIR took the SYSTEM target and wrote
#   ExecStart=/bin/bash /tmp/tmp.XXXX/bg/home/.pi/agent/scripts/… --apply
# into /etc/systemd/system. The mktemp dir was gone before the first tick, so EVERY pass exited 127
# while `systemctl list-timers` kept showing the job scheduled and healthy — an inert enforcer
# produced by the INSTALLER itself.
#
# WHY THE TEST IS A MKTEMP SHAPE AND NOT "/tmp": a cell legitimately runs with HOME=/tmp/cell-home
# and repos under /tmp/cell-ai, so banning /tmp would refuse the real target. What is transient by
# CONSTRUCTION is a `mktemp -d` name (`tmp.` + a random suffix).
is_transient_scratch() { # is_transient_scratch <path>
    local p="$1" t="" t2=""
    [ -n "$p" ] || return 1
    # ⛔ NORMALISE FIRST. `TMPDIR` on macOS carries a TRAILING SLASH, so `mktemp -d "$TMPDIR/tmp.X"`
    # yields a DOUBLE slash — and a naive prefix test against `${TMPDIR%/}/tmp.` MISSES exactly the
    # install this guard exists to refuse (measured while writing the guard it was copied from).
    p="$(printf '%s' "$p" | tr -s '/')"
    case "$p" in
        /tmp/tmp.?*|/var/tmp/tmp.?*|/private/tmp/tmp.?*|/private/var/tmp/tmp.?*) return 0 ;;
        /var/folders/*/*/T/tmp.?*|/private/var/folders/*/*/T/tmp.?*) return 0 ;;
    esac
    # `TMPDIR` may be somewhere else entirely. Compare BOTH spellings: macOS reports
    # /var/folders/... while the physical path a fixture carries is /private/var/folders/...
    for t in "${TMPDIR:-}"; do
        [ -n "$t" ] || continue
        t="$(printf '%s' "$t" | tr -s '/')"
        t="${t%/}"
        [ -n "$t" ] || continue
        case "$t" in /var/*) t2="/private$t" ;; *) t2="$t" ;; esac
        case "$p" in "$t"/tmp.?*|"$t2"/tmp.?*|"/private$t"/tmp.?*) return 0 ;; esac
    done
    return 1
}

# refuse_rendered_value <NAME> <value> — the three ways a value silently changes under `sed`/systemd.
refuse_rendered_value() {
    local n="$1" v="$2"
    case "$v" in
        '') err "REFUSING: $n is EMPTY — systemd cannot run an empty ExecStart argument, and an empty Environment= is a different fact from an unset one"; return 1 ;;
        *\\*) err "REFUSING: $n contains a backslash. The artifact is rendered with sed, where a backslash is an ESCAPE: 's|{{X}}|/tmp/a\\b|' renders '/tmp/ab', exits 0, and leaves no '{{' for the post-render guard to catch — the unit then points at a path that does not exist."; return 1 ;;
        *%*) err "REFUSING: $n contains '%'. systemd expands %-specifiers (%h, %i, %n, %%) inside Environment= and ExecStart=, so the value the unit gets would differ from the value rendered here."; return 1 ;;
        *[[:space:]]*) err "REFUSING: $n contains whitespace. systemd splits unquoted Environment=/ExecStart= values on it, so the unit would start the wrong program."; return 1 ;;
    esac
    return 0
}

refuse_unsafe_values() {
    local v="" p="" bad="" skip_scratch=0
    for v in "PYTHON=$PYTHON" "REAPER=$REAPER" "STATE_DIR=$STATE_DIR" "HOME=$SERVICE_HOME"; do
        p="${v#*=}"
        is_absolute_path "$p" || {
            err "REFUSING: ${v%%=*} '$p' is not an absolute path — systemd resolves ExecStart against the unit's working directory, so the pass would exit 127 every tick"
            return 1
        }
    done
    for v in "PYTHON=$PYTHON" "REAPER=$REAPER" "STATE_DIR=$STATE_DIR" "HOME=$SERVICE_HOME" "PATH=$RENDER_PATH"; do
        refuse_rendered_value "${v%%=*}" "${v#*=}" || return 1
    done
    [ -f "$REAPER" ] && [ -r "$REAPER" ] || {
        err "REFUSING: the reaper '$REAPER' is not a readable regular file — a unit naming it would exit 127 every tick"
        return 1
    }
    # ── the scratch heuristic: skipped ONLY for a genuine scratch OVERRIDE ──────────────────
    # The override is documented as "tests: a temp dir". Nothing stops it naming /etc/systemd/system
    # — which would reproduce the measured defect one env var away — so the bypass is scoped to the
    # HEURISTIC alone. Existence, absoluteness, whitespace, backslash and `%` still apply above and
    # below; a `return` here would bypass them (that is the recorded shape in the sibling installer).
    if [ -n "${SYSTEMD_UNIT_DIR:-}" ] && ! is_real_systemd_dir "$SYSTEMD_UNIT_DIR"; then
        skip_scratch=1
    fi
    if [ "$skip_scratch" = "1" ]; then
        :   # a scratch override (the documented test seam): the heuristic is not applied
    else
        is_transient_scratch "$REAPER"      && bad="REAPER=$REAPER"
        is_transient_scratch "$SERVICE_HOME" && bad="${bad:+$bad; }HOME=$SERVICE_HOME"
        is_transient_scratch "$STATE_DIR"    && bad="${bad:+$bad; }STATE_DIR=$STATE_DIR"
    fi
    if [ -n "$bad" ]; then
        err "REFUSING a render from transient scratch space: $bad"
        err "The unit would point at a directory that is deleted before the first tick, so every pass"
        err "exits 127 while 'list-timers' shows the job as scheduled — the exact inert-enforcer shape"
        err "this installer must never create (agent-infra#2032, measured on pi-cell-2/-3)."
        err "Re-run from the box's real home (a login shell or cloud-cell-bringup.sh), or set"
        err "SYSTEMD_UNIT_DIR to a scratch dir when this is a test."
        return 1
    fi
    return 0
}

# ── sed replacement escaping ──────────────────────────────────────────────────────────────
# `&` in a sed replacement expands to the WHOLE MATCH and `\` starts an escape; a `|` would break the
# pattern delimiter. Backslash is REFUSED outright above rather than escaped, because a path that
# differs after escaping is still a unit pointing somewhere else.
sed_repl() { printf '%s' "$1" | sed -e 's/[&\\|]/\\&/g'; }

# ── rendering ─────────────────────────────────────────────────────────────────────────────
render_stdout() { # render_stdout <template>
    local tpl="$1"
    sed -e "s|{{USER}}|$(sed_repl "$RUN_USER")|g" \
        -e "s|{{HOME}}|$(sed_repl "$SERVICE_HOME")|g" \
        -e "s|{{PATH}}|$(sed_repl "$RENDER_PATH")|g" \
        -e "s|{{STATE_DIR}}|$(sed_repl "$STATE_DIR")|g" \
        -e "s|{{PYTHON}}|$(sed_repl "$PYTHON")|g" \
        -e "s|{{REAPER}}|$(sed_repl "$REAPER")|g" \
        -e "s|{{MODE_FLAG}}|$(sed_repl "$MODE_FLAG")|g" \
        -e "s|{{MODE_SUCCESS_EXIT}}|$(sed_repl "$MODE_SUCCESS_EXIT")|g" \
        -e "s|{{CPU_QUOTA}}|$(sed_repl "$CPU_QUOTA")|g" \
        -e "s|{{MEMORY_HIGH}}|$(sed_repl "$MEMORY_HIGH")|g" \
        -e "s|{{MEMORY_MAX}}|$(sed_repl "$MEMORY_MAX")|g" \
        -e "s|{{MEMORY_SWAP_MAX}}|$(sed_repl "$MEMORY_SWAP_MAX")|g" \
        "$tpl"
}

# render <template> <dest> — one substitution per placeholder, then the unresolved-placeholder
# assertion. `grep -q` takes the FILE, never a pipe: under `pipefail` a `printf | grep -q` returns
# 141 from the writer on a match and the guard would read a CLEAN render as unresolved.
render() { # render <template> <dest>
    local tpl="$1" dest="$2"
    render_stdout "$tpl" >"$dest" || { err "cannot render $tpl"; return 1; }
    if grep -q '{{' "$dest"; then
        err "unresolved placeholder(s) survived the render of $tpl — the unit would exec the literal text:"
        grep -n '{{' "$dest" >&2
        return 1
    fi
    return 0
}

# ── the gate-policy veto (agent-infra#4002) ───────────────────────────────────────────────
vet_unit() { # vet_unit <file> <label>
    local f="$1" label="$2" rc=0
    if [ -z "$GP_GUARD" ] || [ ! -f "$GP_GUARD" ]; then
        err "REFUSING: gate-policy.sh was not found, so the rendered $label was NEVER vetted for a gate bypass."
        err "Looked at: \${AGENT_INFRA_PATH}/scripts/orchestrator-harness/, \$INFRA_ROOT/scripts/orchestrator-harness/,"
        err "           \$SELF_DIR/orchestrator-harness/, \${CELL_HOME}/.pi/agent/scripts/orchestrator-harness/"
        err "An unvetted artifact will not be installed. Point GP_GUARD at a current gate-policy.sh."
        return 1
    fi
    bash "$GP_GUARD" --unit-veto "$f" "$label" || rc=$?
    [ "$rc" -eq 0 ] && return 0
    if [ "$rc" -eq 1 ]; then
        err "REFUSING: the rendered $label carries a GATE-BYPASS environment entry (named above) — a"
        err "scheduled job that hands the hatch to every process it spawns defeats #2319/#623 for ever,"
        err "and no spawned lane can un-inherit it (agent-infra#4002)"
    elif [ "$rc" -eq 2 ]; then
        err "REFUSING: the judge at $GP_GUARD could not GRADE the rendered $label (rc 2 — its preflight"
        err "refused the file: unreadable, or not a regular file). An ungradable artifact is not a clean one."
    else
        err "REFUSING: the judge at $GP_GUARD answered rc=$rc for --unit-veto — either that copy predates"
        err "the flag (agent-infra#4002) or it could not run at all, so the rendered $label was NEVER vetted."
    fi
    return 1
}

# ── interpreter resolution ───────────────────────────────────────────────────────────────
python_ok() { # python_ok <bin>
    local bin="$1"
    [ -n "$bin" ] || return 1
    [ -f "$bin" ] || return 1
    [ -x "$bin" ] || return 1
    "$bin" -c 'import sys; raise SystemExit(0 if sys.version_info>=(3,12) else 1)' >/dev/null 2>&1 || return 1
    return 0
}
python_version_of() { # python_version_of <bin>
    local bin="$1" out=""
    out="$("$bin" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)" || out=""
    printf '%s' "${out:-<no answer>}"
}

# ⛔ NO `PYTHON=""` RESET HERE. It would clobber an operator's `PYTHON` pin after `resolve_everything`
# copied it into `PYTHON_PIN`... which is exactly what happened while writing this file: a pinned
# `PYTHON=/bin/false` was silently replaced by a discovered interpreter, the silently-substituted-pin
# defect the pin rule below exists to prevent. The variable is initialised from the environment in the
# defaults block and this function is the only thing that overwrites it.
resolve_python() {
    local cand="" seen=" " bad=""
    if [ -n "${PYTHON_PIN:-}" ]; then
        # ⛔ A NAMED PIN IS THE WHOLE LIST — the rule the autoscale installer states and this one
        # follows: silently substituting a different interpreter for a pinned one gives an operator
        # NEITHER the interpreter they pinned NOR an error.
        python_ok "$PYTHON_PIN" || {
            err "REFUSING: PYTHON is pinned to '$PYTHON_PIN' and it does not report >= 3.12 (it answered $(python_version_of "$PYTHON_PIN")) — the reaper refuses itself below 3.12 (exit 78), so this unit would be red on every tick. Repoint the pin or unset it."
            return 1
        }
        PYTHON="$PYTHON_PIN"; return 0
    fi
    for cand in "$(command -v python3 2>/dev/null)" \
                "$(command -v python3.12 2>/dev/null)" \
                "$(command -v python3.13 2>/dev/null)" \
                "$(command -v python3.14 2>/dev/null)" \
                "/usr/bin/python3"; do
        [ -n "$cand" ] || continue
        # A ABSOLUTE-ONLY PIN: `command -v` can answer a bare name for a shell function, and a bare
        # name in ExecStart is not a PATH lookup.
        case "$cand" in /*) : ;; *) continue ;; esac
        case "$seen" in *" $cand "*) continue ;; esac
        seen="$seen$cand "
        if python_ok "$cand"; then PYTHON="$cand"; return 0; fi
        bad="$bad
  $cand -> $(python_version_of "$cand")"
    done
    err "REFUSING: no Python >= 3.12 interpreter resolved. Candidates tried and their versions:${bad:-<none found at all>}"
    err "The reaper refuses itself on an older interpreter (exit 78), so this unit would be red on"
    err "every tick for a reason visible right now. Install python3.12, or pin PYTHON=<abs path>."
    return 1
}

# ── reaper resolution ────────────────────────────────────────────────────────────────────
REAPER="${REAPER:-}"
resolve_reaper() {
    local cand=""
    if [ -n "$REAPER" ]; then
        # An explicit pin is the whole list, for the same reason the interpreter pin is.
        is_absolute_path "$REAPER" || { err "REFUSING: REAPER='$REAPER' is not an absolute path — systemd would resolve it against the unit's working directory"; return 1; }
        [ -f "$REAPER" ] && [ -r "$REAPER" ] || { err "REFUSING: REAPER='$REAPER' is not a readable regular file"; return 1; }
        return 0
    fi
    for cand in "${CELL_HOME}/.pi/agent/scripts/reap-runner-orphans.py" \
                 "${INFRA_ROOT:+$INFRA_ROOT/scripts/reap-runner-orphans.py}" \
                 "${SELF_DIR:+$SELF_DIR/reap-runner-orphans.py}"; do
        [ -n "$cand" ] || continue
        [ -f "$cand" ] && [ -r "$cand" ] && { REAPER="$cand"; break; }
    done
    if [ -z "$REAPER" ]; then
        err "REFUSING: reap-runner-orphans.py was not found. Looked at:"
        err "  ${CELL_HOME}/.pi/agent/scripts/reap-runner-orphans.py"
        err "  ${INFRA_ROOT:-<no checkout>}/scripts/reap-runner-orphans.py"
        err "  ${SELF_DIR:-<no self dir>}/reap-runner-orphans.py"
        err "A unit naming a missing script exits 127 on every tick while the timer reads 'scheduled'."
        err "Farm it (pi-bootstrap/setup.sh) or pin REAPER=<abs path>."
        return 1
    fi
    is_absolute_path "$REAPER" || { err "REFUSING: the resolved reaper '$REAPER' is not absolute"; return 1; }
    return 0
}

# ── the runner account: home, state dir, and the uid census ──────────────────────────────
home_for_user() { # home_for_user <user> — the passwd record's home, empty when unknown
    local u="$1" h=""
    h="$(getent passwd "$u" 2>/dev/null | cut -d: -f6)" || h=""
    [ -n "$h" ] || h="$(awk -F: -v u="$u" '$1==u {print $6}' /etc/passwd 2>/dev/null)"
    printf '%s' "${h:-}"
}

# path_access_ok <path> <uid> <gid> <x|r|w> — does that uid:gid hold the bit on EVERY directory
# component (traverse) and on the final component (the named bit)?
# ⛔ WHY THIS IS A STAT WALK AND NOT `sudo -u <user> test -r`: a `sudo -u` probe needs a sudo the
# installer may not have (SUDO="" is a documented value) and would itself be a side effect on a
# `--dry-run`. Mode bits plus the file's own uid/gid answer the same question without running anything.
# STATED LIMIT: supplementary groups are NOT consulted — a reaper account whose only access comes
# through a supplementary group reads as refused here, which is a false BLOCK with a visible reason,
# never a false pass.
path_access_ok() {
    local p="$1" want_uid="$2" want_gid="$3" need="$4" acc="" comp="" bits="" s_uid="" s_gid="" dec=0 trip=0 n=0
    is_absolute_path "$p" || return 1
    while IFS= read -r comp; do
        [ -n "$comp" ] || continue
        acc="$acc/$comp"
        n=$((n + 1))
        [ -e "$acc" ] || return 1
        bits="$(stat -c '%a' "$acc" 2>/dev/null)" || return 1
        case "$bits" in ''|*[!0-7]*) return 1 ;; esac
        s_uid="$(stat -c '%u' "$acc" 2>/dev/null)" || return 1
        s_gid="$(stat -c '%g' "$acc" 2>/dev/null)" || return 1
        dec=$(( 8#$bits ))
        if [ "$s_uid" = "$want_uid" ]; then
            trip=$(( (dec >> 6) & 7 ))
        elif [ "$s_gid" = "$want_gid" ]; then
            trip=$(( (dec >> 3) & 7 ))
        else
            trip=$(( dec & 7 ))
        fi
        # The final component is graded on `need`; every ancestor only has to be traversable.
        if [ "$acc" = "$p" ]; then
            case "$need" in
                r) [ $(( trip & 4 )) -ne 0 ] || return 1 ;;
                w) [ $(( trip & 2 )) -ne 0 ] || return 1 ;;
                x) [ $(( trip & 1 )) -ne 0 ] || return 1 ;;
                *) return 1 ;;
            esac
        else
            # `root` traverses a directory without any x bit; nobody else does.
            if [ "$want_uid" = "0" ]; then : ; else [ $(( trip & 1 )) -ne 0 ] || return 1; fi
        fi
    done <<<"$(printf '%s' "$p" | tr '/' '\n')"
    # ⛔ THE ITERATION COUNT IS PART OF THE VERDICT, not decoration: a feeder that produced nothing
    # would leave the loop un-run and this function returning SUCCESS over zero components — the
    # empty-as-pass shape this repo bans.
    [ "$n" -gt 0 ] || return 1
    return 0
}

uid_of_user() { # uid_of_user <user>
    local u="$1" out=""
    out="$(id -u "$u" 2>/dev/null)" || out=""
    case "$out" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$out" ;; esac
}
gid_of_user() { # gid_of_user <user>
    local u="$1" out=""
    out="$(id -g "$u" 2>/dev/null)" || out=""
    case "$out" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$out" ;; esac
}

# unit_user_of <file> — the `User=` a unit's `[Service]` section actually sets. Read through the
# SHARED grammar (`normalize_unit_lines`), because `User = root` is a legal spelling and a line match
# on `^User=` misses it — and a missed `User=` here means the uid census silently checks nothing.
unit_user_of() { # unit_user_of <file>
    local f="$1" txt="" out=""
    [ -f "$f" ] || return 0
    txt="$(normalize_unit_lines < "$f")"
    out="$(printf '%s\n' "$txt" | awk '
        /^\[/ { s = substr($0, 2); sub(/\].*$/, "", s); sec = s; next }
        sec != "Service" { next }
        /^User=/ { print substr($0, 6); exit }')"
    printf '%s' "$out"
}

# live_runner_users — the accounts that own a LIVE runner process.
# ⛔ THE BRACKET TRICK IS LOAD-BEARING: `[R]unner.Worker` is a regex that matches the literal text
# `Runner.Worker` but does NOT match itself, so this census cannot report the shell/awk running it.
live_runner_users() {
    local out=""
    out="$(ps -eo user=,args= 2>/dev/null | awk '/[R]unner\.Worker|[R]unner\.Listener/ { print $1 }' | LC_ALL=C sort -u)" || out=""
    printf '%s' "$out"
}

refuse_uid_mismatch() {
    local lvals="" bad="" u="" usr="" n=0
    # (a) what the runner UNITS say they run as.
    for u in "$UNIT_DIR"/actions.runner.*.service; do
        [ -f "$u" ] || continue
        n=$((n + 1))
        usr="$(unit_user_of "$u")"
        [ -n "$usr" ] || continue
        [ "$usr" = "$RUN_USER" ] || bad="${bad}${bad:+; }${u##*/} runs User=$usr"
    done
    # (b) what the LIVE processes actually are. A unit can say nothing and still run as another uid.
    if [ "$(uid_of_user "$RUN_USER")" != "0" ]; then
        lvals="$(live_runner_users)"
        while IFS= read -r usr; do
            [ -n "$usr" ] || continue
            n=$((n + 1))
            [ "$usr" = "$RUN_USER" ] || bad="${bad}${bad:+; }a live Runner process runs as $usr"
        done <<<"$lvals"
    fi
    # `n` is a CENSUS count, never a verdict — an empty population is not evidence of agreement, so it
    # is not treated as one; the refusal below is driven by `bad` alone.
    if [ -n "$bad" ]; then
        err "REFUSING: the reaper would run as '$RUN_USER' but this box has runner processes under another account:"
        err "  $bad"
        err "A reaper running as uid A cannot signal uid B's orphans: every pass would answer EPERM while"
        err "the unit installed, enabled and reported green — an inert enforcer on a five-minute clock."
        err "Re-run with --runner-user <the account the runners actually run as>, or as that account."
        return 1
    fi
    return 0
}

# ── slice sizing ─────────────────────────────────────────────────────────────────────────
read_nproc() {
    local n=""
    n="$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null)" || n=""
    case "$n" in ''|*[!0-9]*) n="0" ;; esac
    printf '%s' "$n"
}
read_mem_total_mb() {
    local kb=""
    kb="$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null)" || kb=""
    case "$kb" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
    if [ "$kb" -lt 1024 ]; then printf '0'; return 0; fi
    printf '%s' $(( kb / 1024 ))
}
# mem_to_mb <value> — parse the rendered `M`/`G` form back to whole MB. Returns 1 on anything that is
# not `<digits>M`, `<digits>G` or the literal `0`, because a bad value is BAKED INTO A PERSISTENT UNIT
# and systemd would silently ignore the directive.
mem_to_mb() {
    local v="$1" n="" unit=""
    case "$v" in
        0) printf '0'; return 0 ;;
        *M) unit="M"; n="${v%M}" ;;
        *G) unit="G"; n="${v%G}" ;;
        *) return 1 ;;
    esac
    case "$n" in ''|*[!0-9]*|0*) return 1 ;; esac
    if [ "$unit" = "G" ]; then printf '%s' $(( n * 1024 )); else printf '%s' "$n"; fi
}
mem_value_ok() { # mem_value_ok <value>
    case "$1" in
        0) return 0 ;;
        [1-9]*[MG]) case "${1%[MG]}" in ''|*[!0-9]*) return 1 ;; esac; return 0 ;;
    esac
    return 1
}

CPU_QUOTA=""; MEMORY_HIGH=""; MEMORY_MAX=""; MEMORY_SWAP_MAX=""
size_slice() {
    local nproc_n=0 q=""; mh_mb=0 mm_mb=0 total_mb=0 mh_parsed="" mm_parsed=""
    nproc_n="$(read_nproc)"
    if [ "$nproc_n" -le 0 ]; then
        err "REFUSING: could not read this box's CPU count (sysctl/nproc/getconf all answered nothing or nonsense) — CPUQuota= is derived from it and guessing a ceiling is how a slice silently caps a box at the wrong size"
        return 1
    fi
    total_mb="$(read_mem_total_mb)"
    if [ "$total_mb" -le 0 ]; then
        err "REFUSING: could not read MemTotal: from /proc/meminfo — MemoryHigh=/MemoryMax= are derived from it"
        return 1
    fi
    # CPUQuota — per-CORE semantics: `100%` is ONE core (systemd.resource-control(5)), so `600%` is
    # six. Above 4 cores take 75% of the box; at or below 4 take `nproc*100 - 50`, i.e. leave HALF A
    # CORE for the supervisor. The runner must never be able to starve the host or the peer pi lanes.
    if [ "$nproc_n" -le 4 ]; then
        q=$(( nproc_n * 100 - 50 ))
    else
        q=$(( nproc_n * 75 ))
    fi
    [ "$q" -lt 100 ] && q=100
    CPU_QUOTA="${RUNNER_ORPHANS_CPU_QUOTA:-${q}%}"
    case "$CPU_QUOTA" in
        [1-9]*%) case "${CPU_QUOTA%\%}" in ''|*[!0-9]*) err "REFUSING: RUNNER_ORPHANS_CPU_QUOTA='$CPU_QUOTA' does not match <N>% (systemd.resource-control(5): 100% is one core)"; return 1 ;; esac ;;
        *) err "REFUSING: RUNNER_ORPHANS_CPU_QUOTA='$CPU_QUOTA' does not match <N>% — it is rendered into a persistent unit"; return 1 ;;
    esac
    mh_mb=$(( total_mb * 65 / 100 )); [ "$mh_mb" -lt 1024 ] && mh_mb=1024
    mm_mb=$(( total_mb * 80 / 100 )); [ "$mm_mb" -lt 1536 ] && mm_mb=1536
    MEMORY_HIGH="${RUNNER_ORPHANS_MEMORY_HIGH:-${mh_mb}M}"
    MEMORY_MAX="${RUNNER_ORPHANS_MEMORY_MAX:-${mm_mb}M}"
    MEMORY_SWAP_MAX="${RUNNER_ORPHANS_MEMORY_SWAP_MAX:-2G}"
    mem_value_ok "$MEMORY_HIGH" || { err "REFUSING: RUNNER_ORPHANS_MEMORY_HIGH='$MEMORY_HIGH' is not <N>M, <N>G or 0 — it is rendered into a persistent unit"; return 1; }
    mem_value_ok "$MEMORY_MAX" || { err "REFUSING: RUNNER_ORPHANS_MEMORY_MAX='$MEMORY_MAX' is not <N>M, <N>G or 0 — it is rendered into a persistent unit"; return 1; }
    mem_value_ok "$MEMORY_SWAP_MAX" || { err "REFUSING: RUNNER_ORPHANS_MEMORY_SWAP_MAX='$MEMORY_SWAP_MAX' is not <N>M, <N>G or 0 — it is rendered into a persistent unit"; return 1; }
    mh_parsed="$(mem_to_mb "$MEMORY_HIGH")" || { err "REFUSING: cannot parse MemoryHigh='$MEMORY_HIGH' back to MB"; return 1; }
    mm_parsed="$(mem_to_mb "$MEMORY_MAX")" || { err "REFUSING: cannot parse MemoryMax='$MEMORY_MAX' back to MB"; return 1; }
    # ⛔ MemoryHigh > MemoryMax is a unit systemd REJECTS ("MemoryHigh= must be lower than MemoryMax=");
    # it is not a soft warning. 0 means "no limit" in systemd, so it may only pair with 0.
    if [ "$mm_parsed" -eq 0 ] && [ "$mh_parsed" -ne 0 ]; then
        err "REFUSING: MemoryMax=0 (unlimited) with MemoryHigh=$MEMORY_HIGH — systemd cannot throttle above an absent wall"
        return 1
    fi
    if [ "$mm_parsed" -ne 0 ] && [ "$mh_parsed" -gt "$mm_parsed" ]; then
        err "REFUSING: MemoryHigh=$MEMORY_HIGH (${mh_parsed}M) is ABOVE MemoryMax=$MEMORY_MAX (${mm_parsed}M) — systemd refuses that pair, so the slice would not load at all"
        return 1
    fi
    if [ "$mm_parsed" -gt "$total_mb" ]; then
        err "WARNING: MemoryMax=$MEMORY_MAX (${mm_parsed}M) is above this box's MemTotal (${total_mb}M) — the wall cannot be reached, so only MemoryHigh= throttles"
    fi
    NPROC="$nproc_n"
    MEM_TOTAL_MB="$total_mb"
    return 0
}

# ── target selection: SYSTEM only, never `--user` ─────────────────────────────────────────
TARGET=""; UNIT_DIR=""; SYSCTL=""
choose_systemd_target() {
    if [ -n "${SYSTEMD_UNIT_DIR:-}" ]; then
        TARGET="override"; UNIT_DIR="$SYSTEMD_UNIT_DIR"; SYSCTL="${SYSTEMCTL:-systemctl}"; return 0
    fi
    # `${SUDO:-sudo -n}` cannot be EMPTY (`:-` substitutes on empty too), so the documented
    # "SUDO= skips the sudo probe" branch would be unreachable. `${SUDO+x}` distinguishes unset from
    # set-to-empty, and a pinned SYSTEMCTL is honoured on the system target too (a pinned path
    # silently ignored is the same defect find_delegate refuses).
    if [ -z "${SUDO+x}" ] && sudo -n true >/dev/null 2>&1; then
        TARGET="system"; UNIT_DIR="/etc/systemd/system"; SYSCTL="${SYSTEMCTL:-sudo -n systemctl}"; return 0
    fi
    if [ -n "${SUDO+x}" ] && { [ -z "$SUDO" ] || $SUDO true >/dev/null 2>&1; }; then
        TARGET="system"; UNIT_DIR="/etc/systemd/system"; SYSCTL="${SYSTEMCTL:-${SUDO:+$SUDO }systemctl}"; return 0
    fi
    err "REFUSING: no usable systemd SYSTEM target."
    err "  \`sudo -n true\` did not answer${SUDO+x:+ (SUDO=${SUDO:-<empty>} is set, so that is the driver in use)}, and SYSTEMD_UNIT_DIR is unset."
    err "  ⛔ THIS INSTALLER DELIBERATELY HAS NO --user FALLBACK. A user manager cannot own"
    err "  actions.runner.*.service: those are SYSTEM units written by actions/runner's own svc.sh, so a"
    err "  user-scope drop-in would land in a directory systemd never consults for that unit, and the"
    err "  timer would fire usefully-nothing — an INERT ENFORCER that reports green."
    err "  Give this box passwordless sudo (or set SUDO), or pass SYSTEMD_UNIT_DIR for a test."
    return 1
}

as_root() { # as_root <cmd...> — run in the target's own authority, honouring SUDO's three states
    case "$TARGET" in
        override)
            "$@" ;;
        *)
            if [ -n "${SUDO+x}" ]; then
                if [ -z "$SUDO" ]; then "$@"; else $SUDO "$@"; fi
            else
                sudo -n "$@"
            fi ;;
    esac
}

# ── installed-artifact read-back ─────────────────────────────────────────────────────────
service_effective_unit() { # prints the text systemd will load for our service; rc 1 when unknowable
    local out=""
    out="$(unit_text_effective "$SYSCTL" "$TARGET" "$UNIT_DIR" "$UNIT_NAME.service")" || return 1
    [ -n "$out" ] || return 1
    printf '%s' "$out"
}

verify_installed_unit() {
    local unit="" execs="" exec="" hit=0 line="" py_hit=0 rp_hit=0 md_hit=0
    if ! unit="$(service_effective_unit)"; then
        err "REFUSING to report this as installed: the installed unit could not be READ BACK from the"
        err "  $TARGET manager. An unreadable artifact is not a verified one, and a unit that runs a path"
        err "  we did not render is the 127-every-tick defect itself."
        return 1
    fi
    execs="$(effective_execstarts "$unit")"
    if [ -z "$execs" ]; then
        err "REFUSING: the INSTALLED unit carries no ExecStart= in [Service] — systemd cannot start it"
        err "  (a truncated write, or a drop-in that reset the list). Re-run after fixing"
        err "  $UNIT_DIR/$UNIT_NAME.service"
        return 1
    fi
    # One of OUR effective commands must name BOTH the pinned interpreter AND the pinned reaper. A
    # drop-in that REPLACES ExecStart leaves ours absent, which is what this catches.
    while IFS= read -r exec; do
        [ -n "$exec" ] || continue
        case "$exec" in
            *"$PYTHON"*) py_hit=1 ;;
            *) py_hit=0 ;;
        esac
        case "$exec" in
            *"$REAPER"*) rp_hit=1 ;;
            *) rp_hit=0 ;;
        esac
        case "$exec" in
            *"$MODE_FLAG"*) md_hit=1 ;;
            *) md_hit=0 ;;
        esac
        if [ "$py_hit$rp_hit$md_hit" = "111" ]; then hit=1; line="$exec"; break; fi
    done <<<"$execs"
    if [ "$hit" != "1" ]; then
        err "REFUSING: the INSTALLED unit does not run what this install rendered."
        err "  rendered interpreter: $PYTHON"
        err "  rendered reaper:      $REAPER"
        err "  rendered mode flag:   $MODE_FLAG"
        err "  installed ExecStart:  $(printf '%s' "$execs" | head -1)"
        err "  A unit whose ExecStart names a different copy is the measured 'installed but 127s every"
        err "  tick' shape. Drop-ins that could have replaced it:"
        for _c in "$UNIT_DIR/$UNIT_NAME.service.d"/*.conf; do
            [ -f "$_c" ] && err "    $_c"
        done
        return 1
    fi
    # A directive that moves the environment BEHIND `Environment=` makes the HOME unverifiable, so it
    # is refused rather than glossed over (the shared lib owns that list; see its header).
    local hazards=""
    hazards="$(env_compile_hazards "$unit")"
    if [ -n "$hazards" ]; then
        err "REFUSING: the installed unit carries a directive that changes its environment BEHIND the"
        err "  Environment= lines this read-back can see (EnvironmentFile= / UnsetEnvironment= /"
        err "  PassEnvironment=, or a '%'-specifier / C-style escape that can spell a variable name):"
        printf '%s\n' "$hazards" | sed -n 's/^/  /p' >&2
        return 1
    fi
    local envmap=""
    envmap="$(effective_env "$unit")"
    if grep -q '^!unparseable:' <<<"$envmap"; then
        err "REFUSING: the installed unit carries an Environment= line this parser cannot evaluate (an"
        err "  unterminated quote) — systemd abandons that line, so its variables cannot be verified:"
        printf '%s\n' "$envmap" | sed -n 's/^!unparseable:/  /p' >&2
        return 1
    fi
    local got_home=""
    got_home="$(printf '%s\n' "$envmap" | sed -n 's/^HOME=//p')"
    if [ "$got_home" != "$SERVICE_HOME" ]; then
        err "REFUSING: the installed unit's HOME ('${got_home:-<unset>}') is not the home this install rendered ('$SERVICE_HOME')"
        return 1
    fi
    log_line "  verify: ExecStart + HOME read back from the installed artifact (target=$TARGET)"
    log_line "          $line"
    return 0
}

# ── the drop-in: bytes, and the write ────────────────────────────────────────────────────
BASELINE_EMBEDDED=0
baseline_bytes() {
    local src="$TEMPLATES_DIR/actions-runner-restart-memory-default.conf"
    BASELINE_EMBEDDED=0
    if [ -n "$TEMPLATES_DIR" ] && [ -f "$src" ] && [ -r "$src" ]; then
        cat "$src"
        return 0
    fi
    # The EMBEDDED copy exists for a FARM-ONLY box (e.g. runner_autoscale.py calling
    # --apply-dropins --no-reload --unit when TEMPLATES_DIR / AGENT_INFRA_PATH is unset).
    # It matches templates/systemd/actions-runner-restart-memory-default.conf byte-for-byte;
    # the caller notes when the embedded copy is used.
    BASELINE_EMBEDDED=1
    cat <<'BASELINE_EOF'
# 05-restart-and-memory-default.conf — baseline runner self-recovery & per-runner OOM containment (agent-infra#4478)
# Sorts before 10-restart-and-memory.conf, runner.conf, restart-on-failure.conf, and 20-orphan-containment.conf.
# User=cmux safe: declares NO ProtectHome=, HOME=, Slice=, KillMode=, or TimeoutStopSec=.
[Unit]
StartLimitIntervalSec=1h
StartLimitBurst=20

[Service]
Restart=on-failure
RestartSec=30s
OOMPolicy=stop
MemoryMax=8G
BASELINE_EOF
    return 0
}

DROPIN_EMBEDDED=0
dropin_bytes() {
    local src="$TEMPLATES_DIR/actions-runner-dropin.conf"
    DROPIN_EMBEDDED=0
    if [ -n "$TEMPLATES_DIR" ] && [ -f "$src" ] && [ -r "$src" ]; then
        cat "$src"
        return 0
    fi
    # The EMBEDDED copy exists for a FARM-ONLY box, where no template tree is present. It is the
    # canonical FOUR-LINE body and nothing else: a copy of the template's commentary would be a second
    # place for the contract to drift, and the caller SAYS which copy was used so an operator knows to
    # diff the template afterwards.
    DROPIN_EMBEDDED=1
    cat <<'DROPIN_EOF'
[Service]
Slice=pi-runners.slice
KillMode=mixed
TimeoutStopSec=90s
DROPIN_EOF
    return 0
}

collect_runner_units() {
    local f="" base=""
    for f in "$UNIT_DIR"/actions.runner.*.service; do
        [ -f "$f" ] || continue
        base="${f##*/}"
        printf '%s\n' "$base"
    done
}

# warn_shadowing_dropins <unit> — a drop-in that sorts AFTER ours and declares one of OUR keys wins,
# and the containment is then silently inert. WARN ONLY, never refuse: a box may legitimately own
# that key. What must never happen is it happening WITHOUT the operator being told.
warn_shadowing_dropins() {
    local u="$1" ddir="$UNIT_DIR/$1.d" f="" base="" later="" txt="" key=""
    [ -d "$ddir" ] || return 0
    for f in "$ddir"/*.conf; do
        [ -f "$f" ] || continue
        base="${f##*/}"
        [ "$base" = "$DROPIN_NAME" ] && continue
        later="$(printf '%s\n%s\n' "$DROPIN_NAME" "$base" | LC_ALL=C sort | tail -1)"
        [ "$later" = "$base" ] || continue
        txt="$(normalize_unit_lines < "$f")"
        for key in Slice KillMode TimeoutStopSec; do
            if grep -q "^${key}=" <<<"$txt"; then
                err "WARNING: $f declares ${key}= and sorts AFTER $DROPIN_NAME — the LATER file wins, so"
                err "         this containment is INERT for $u. Move that file to sort before 20-, or merge"
                err "         the two so one file owns the key."
            fi
        done
    done
    return 0
}

stage_dropins() {
    local tmpd="$1" name=""
    baseline_bytes >"$tmpd/$BASELINE_NAME" || return 1
    dropin_bytes >"$tmpd/$DROPIN_NAME" || return 1
    for name in "${DROPIN_NAMES[@]}"; do
        vet_unit "$tmpd/$name" "$name" || return 1
    done
}

install_one_dropin() { # install_one_dropin <unit> <scratch-dir> <name>
    local u="$1" tmpd="$2" name="$3" ddir="$UNIT_DIR/$1.d" dest=""
    dest="$ddir/$name"
    if [ -f "$dest" ] && cmp -s "$tmpd/$name" "$dest"; then
        log_line "  drop-in: $dest (unchanged)"
        return 0
    fi
    as_root mkdir -p "$ddir" 2>/dev/null || { err "cannot create $ddir (target=$TARGET)"; return 1; }
    as_root install -m 0644 "$tmpd/$name" "$dest" || { err "cannot write $dest (target=$TARGET)"; return 1; }
    log_line "  drop-in: $dest (written, changed=1)"
}

apply_dropins() { # apply_dropins <require:0|1> <scratch-dir> [unit]
    local require="$1" tmpd="$2" units="" u="" name="" n=0 rc=0
    units="${3:-$(collect_runner_units)}"
    if [ -z "$units" ]; then
        err "NOTE: no actions.runner.*.service in $UNIT_DIR. Re-run --apply-dropins once a runner exists."
        [ "$require" = "1" ] && return 1
        return 0
    fi
    while IFS= read -r u; do
        [ -n "$u" ] || continue
        n=$((n + 1))
        for name in "${DROPIN_NAMES[@]}"; do
            install_one_dropin "$u" "$tmpd" "$name" || rc=1
        done
        warn_shadowing_dropins "$u"
    done <<<"$units"
    if [ "$n" -le 0 ]; then
        err "REFUSING to report success: the runner-unit list was EMPTY after a non-empty scan (a glob"
        err "that matched nothing would otherwise pass by not running)"
        return 1
    fi
    if [ "$BASELINE_EMBEDDED" = "1" ]; then
        log_line "  note: $BASELINE_NAME was sourced from the EMBEDDED copy"
    fi
    if [ "$DROPIN_EMBEDDED" = "1" ]; then
        log_line "  note: $DROPIN_NAME was sourced from the EMBEDDED copy"
    fi
    return "$rc"
}

# ── the verbs ────────────────────────────────────────────────────────────────────────────
workdir_action() {
    local d=""
    d="$(mktemp -d "${TMPDIR:-/tmp}/runner-orphans-unit.XXXXXX")" || return 1
    printf '%s' "$d"
}

# resolve_everything — the shared head of --install/--report-only/--dry-run. Kept in one place so a
# preview and a real install can never disagree about a value.
resolve_everything() {
    local uid="" gid=""
    case "$RUN_USER" in
        '') err "REFUSING: --runner-user is empty"; return 1 ;;
        */*|*[[:space:]]*|*%*|*\\*) err "REFUSING: --runner-user '$RUN_USER' contains '/', whitespace, '%' or a backslash — it is rendered into User= and used to derive a state dir"; return 1 ;;
    esac
    uid="$(uid_of_user "$RUN_USER")"
    gid="$(gid_of_user "$RUN_USER")"
    if [ -z "$uid" ] || [ -z "$gid" ]; then
        err "REFUSING: --runner-user '$RUN_USER' is not an account on this box (id -u answered nothing)"
        return 1
    fi
    RUN_UID="$uid"; RUN_GID="$gid"
    if [ "$RUN_USER" = "$(id -un)" ]; then
        SERVICE_HOME="${HOME:-}"
        [ -n "$SERVICE_HOME" ] || { err "REFUSING: \$HOME is not set, so User=$RUN_USER's home cannot be rendered"; return 1; }
    else
        SERVICE_HOME="$(home_for_user "$RUN_USER")"
        [ -n "$SERVICE_HOME" ] || { err "REFUSING: could not read a home directory for '$RUN_USER' from the passwd record — Environment=HOME= would render empty"; return 1; }
    fi
    # STATE_DIR default: the invoking user's own state dir, or a system-owned one when the reaper runs
    # as a DIFFERENT account. ⛔ Never `$HOME/.pi/...` for another user: the invoking operator's home is
    # not theirs, and the unit would fail its first write.
    if [ -n "${RUNNER_ORPHANS_STATE_DIR:-}" ]; then
        STATE_DIR="$RUNNER_ORPHANS_STATE_DIR"
    elif [ "$RUN_USER" = "$(id -un)" ]; then
        STATE_DIR="${HOME:-}/.pi/agent/state"
    else
        STATE_DIR="$TABLE_HINT"
    fi
    PYTHON_PIN="${PYTHON:-}"
    resolve_python || return 1
    resolve_reaper || return 1
    size_slice || return 1
    refuse_unsafe_values || return 1
    # Every component of the reaper's path must be traversable and the file readable by the TARGET
    # account: a reaper that cannot read its own script is an interpreter error every five minutes.
    if ! path_access_ok "$REAPER" "$RUN_UID" "$RUN_GID" r; then
        err "REFUSING: $REAPER is not readable by the account the unit runs as (uid $RUN_UID): every"
        err "pass would fail to load the script while the timer still read 'scheduled'."
        return 1
    fi
    if ! path_access_ok "$PYTHON" "$RUN_UID" "$RUN_GID" x; then
        err "REFUSING: $PYTHON is not executable by the account the unit runs as (uid $RUN_UID): the"
        err "service would fail 203/EXEC on every tick."
        return 1
    fi
    return 0
}

# ensure_state_dir — create unless --dry-run, and prove the TARGET account can write it.
ensure_state_dir() {
    local uid_owner="" 
    if [ "$DRY_RUN" = "1" ]; then
        if [ -e "$STATE_DIR" ]; then
            if path_access_ok "$STATE_DIR" "$RUN_UID" "$RUN_GID" w; then
                log_line "  state:  $STATE_DIR (exists, writable by $RUN_USER)"
            else
                err "REFUSING: state dir '$STATE_DIR' exists and is not writable by '$RUN_USER' — every pass would fail its own record write"
                return 1
            fi
        else
            log_line "dry-run: would create the state dir $STATE_DIR (owned by $RUN_USER)"
        fi
        return 0
    fi
    as_root mkdir -p "$STATE_DIR" 2>/dev/null || true
    if [ ! -d "$STATE_DIR" ]; then
        err "REFUSING: cannot create the state dir '$STATE_DIR' (target=$TARGET)"
        return 1
    fi
    if ! path_access_ok "$STATE_DIR" "$RUN_UID" "$RUN_GID" w; then
        # Hand it to the account the unit runs as — an operator may have created it as root.
        as_root chown "$RUN_USER" "$STATE_DIR" >/dev/null 2>&1 || true
        if ! path_access_ok "$STATE_DIR" "$RUN_UID" "$RUN_GID" w; then
            err "REFUSING: state dir '$STATE_DIR' is not writable by '$RUN_USER' (uid $RUN_UID) even after chown — every pass would fail its own record write, silently"
            return 1
        fi
    fi
    uid_owner="$(stat -c '%U' "$STATE_DIR" 2>/dev/null)" || uid_owner=""
    log_line "  state:  $STATE_DIR (owner ${uid_owner:-?})"
    return 0
}

do_install() {
    local src_svc="" src_tim="" src_slice="" tmpd="" changed=0
    if [ "$PLATFORM" = "Darwin" ]; then
        err "REFUSING: this installer is LINUX-ONLY and this host is Darwin."
        err "The defect it answers is systemd-specific: actions/runner's svc.sh writes KillMode=process"
        err "into a SYSTEMD unit, and that directive does not exist under launchd. There is nothing here"
        err "to install on a Mac, and a Mac must never receive a Linux unit file — so this refuses rather"
        err "than printing a summary over nothing (ELDATO_PLATFORM is the RENDER seam for suites; it does"
        err "not make Darwin installable)."
        return 1
    fi
    resolve_everything || return 1
    if [ -z "$TEMPLATES_DIR" ] || [ ! -d "$TEMPLATES_DIR" ]; then
        err "REFUSING: no templates dir. Looked at:"
        err "  \${TEMPLATES_DIR}  (${TEMPLATES_DIR:-<unset>})"
        err "  \${AGENT_INFRA_PATH}/templates/systemd  (${AGENT_INFRA_PATH:-<unset>})"
        err "  ${INFRA_ROOT:-<no checkout>}/templates/systemd"
        err "  ${SELF_DIR:-<no self dir>}/../templates/systemd"
        return 1
    fi
    src_svc="$TEMPLATES_DIR/$UNIT_NAME.service"
    src_tim="$TEMPLATES_DIR/$UNIT_NAME.timer"
    src_slice="$TEMPLATES_DIR/$SLICE_NAME.slice"
    if [ ! -f "$src_svc" ] || [ ! -f "$src_tim" ] || [ ! -f "$src_slice" ]; then
        err "REFUSING: templates missing under $TEMPLATES_DIR — expected all three:"
        err "  $UNIT_NAME.service   $([ -f "$src_svc" ] && printf present || printf MISSING)"
        err "  $UNIT_NAME.timer     $([ -f "$src_tim" ] && printf present || printf MISSING)"
        err "  $SLICE_NAME.slice    $([ -f "$src_slice" ] && printf present || printf MISSING)"
        return 1
    fi

    # ── render, then VET, before a single byte is installed ─────────────────────────────────
    # The veto runs in BOTH modes: a preview that shows what an install would REFUSE is a preview of a
    # box that will not exist (the sibling installer records the same decision).
    tmpd="$(workdir_action)" || { err "cannot create a temp dir"; return 1; }
    render "$src_svc" "$tmpd/$UNIT_NAME.service" || { rm -rf "$tmpd"; return 1; }
    render "$src_tim" "$tmpd/$UNIT_NAME.timer" || { rm -rf "$tmpd"; return 1; }
    render "$src_slice" "$tmpd/$SLICE_NAME.slice" || { rm -rf "$tmpd"; return 1; }
    stage_dropins "$tmpd" || { rm -rf "$tmpd"; return 1; }
    vet_unit "$tmpd/$UNIT_NAME.service" "$UNIT_NAME.service" || { rm -rf "$tmpd"; return 1; }
    vet_unit "$tmpd/$UNIT_NAME.timer" "$UNIT_NAME.timer" || { rm -rf "$tmpd"; return 1; }

    if [ "$DRY_RUN" = "1" ]; then
        ensure_state_dir || { rm -rf "$tmpd"; return 1; }
        log_line "dry-run: nothing below is installed, enabled or written outside $tmpd"
        log_line "  mode:   $MODE_FLAG  (SuccessExitStatus=$MODE_SUCCESS_EXIT)"
        log_line "  user:   $RUN_USER  home=$SERVICE_HOME"
        log_line "  python: $PYTHON"
        log_line "  reaper: $REAPER"
        log_line "  slice:  CPUQuota=$CPU_QUOTA MemoryHigh=$MEMORY_HIGH MemoryMax=$MEMORY_MAX MemorySwapMax=$MEMORY_SWAP_MAX  (nproc=$NPROC, MemTotal=${MEM_TOTAL_MB}M)"
        log_line "  judge:  $GP_GUARD"
        log_line "--- $UNIT_NAME.service ---"; sed 's/^/  /' "$tmpd/$UNIT_NAME.service"
        log_line "--- $UNIT_NAME.timer ---"; sed 's/^/  /' "$tmpd/$UNIT_NAME.timer"
        log_line "--- $SLICE_NAME.slice ---"; sed 's/^/  /' "$tmpd/$SLICE_NAME.slice"
        if [ "$BASELINE_EMBEDDED" = "1" ]; then
            log_line "--- $BASELINE_NAME (EMBEDDED copy: no template tree) ---"
        else
            log_line "--- $BASELINE_NAME ---"
        fi
        sed 's/^/  /' "$tmpd/$BASELINE_NAME"
        if [ "$DROPIN_EMBEDDED" = "1" ]; then
            log_line "--- $DROPIN_NAME (EMBEDDED copy: no template tree) ---"
        else
            log_line "--- $DROPIN_NAME ---"
        fi
        sed 's/^/  /' "$tmpd/$DROPIN_NAME"
        rm -rf "$tmpd"
        return 0
    fi

    choose_systemd_target || { rm -rf "$tmpd"; return 1; }
    # ⛔ THE UID CENSUS IS THE ONE GUARD A TEST OVERRIDE *DOES* SKIP, and only because a fixture has no
    # runner units and no runner processes of its own — the census reads the LIVE box, so running it
    # under a scratch SYSTEMD_UNIT_DIR would judge a temp directory against a real fleet. Every real
    # install (target=system) runs it.
    if [ "$TARGET" != "override" ]; then
        refuse_uid_mismatch || { rm -rf "$tmpd"; return 1; }
    fi
    ensure_state_dir || { rm -rf "$tmpd"; return 1; }

    # Idempotence: identical bytes are not rewritten. A `daemon-reload` + restart on every bring-up
    # resets the timer's bookkeeping and re-runs the pass at every check.
    cmp -s "$tmpd/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.service" || changed=1
    cmp -s "$tmpd/$UNIT_NAME.timer" "$UNIT_DIR/$UNIT_NAME.timer" || changed=1
    cmp -s "$tmpd/$SLICE_NAME.slice" "$UNIT_DIR/$SLICE_NAME.slice" || changed=1
    as_root mkdir -p "$UNIT_DIR" 2>/dev/null || true
    as_root install -m 0644 "$tmpd/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.service" \
        && as_root install -m 0644 "$tmpd/$UNIT_NAME.timer" "$UNIT_DIR/$UNIT_NAME.timer" \
        && as_root install -m 0644 "$tmpd/$SLICE_NAME.slice" "$UNIT_DIR/$SLICE_NAME.slice" \
        || { err "install failed writing $UNIT_DIR (target=$TARGET)"; rm -rf "$tmpd"; return 1; }
    apply_dropins 0 "$tmpd" || { rm -rf "$tmpd"; return 1; }
    rm -rf "$tmpd"

    $SYSCTL daemon-reload >/dev/null 2>&1 || { err "$SYSCTL daemon-reload failed — the units are on disk but not seen by the manager"; return 1; }
    # ⛔ THE READ-BACK RUNS BEFORE `enable --now`. A unit systemd would refuse — or one a drop-in
    # points somewhere else — must not be left ARMED and firing every five minutes while the installer
    # exits 1. The install has to fail BEFORE the clock starts.
    verify_installed_unit || return 1
    $SYSCTL enable --now "$UNIT_NAME.timer" || { err "could not enable/start $UNIT_NAME.timer — an installed timer that is not enabled never fires"; return 1; }

    log_line "installed: target=$TARGET dir=$UNIT_DIR changed=$changed"
    log_line "  reaper: $REAPER"
    log_line "  python: $PYTHON"
    log_line "  mode:   $MODE_FLAG  (SuccessExitStatus=$MODE_SUCCESS_EXIT)"
    log_line "  user:   $RUN_USER  home=$SERVICE_HOME"
    log_line "  slice:  CPUQuota=$CPU_QUOTA MemoryHigh=$MEMORY_HIGH MemoryMax=$MEMORY_MAX MemorySwapMax=$MEMORY_SWAP_MAX"
    log_line "  judge:  $GP_GUARD"
    if $SYSCTL is-enabled "$UNIT_NAME.timer" >/dev/null 2>&1; then
        log_line "  timer:  enabled"
    else
        err "the timer is NOT enabled after install — the reaper will not run unattended"
        return 1
    fi
    # A runner that was live BEFORE the drop-in stays in its old cgroup until it is restarted, and the
    # containment is not in force for it until then. SAY it here rather than let --status be the first
    # place the operator learns it.
    if [ -n "$(collect_runner_units)" ]; then
        log_line "  next:   existing actions.runner units keep their OLD cgroup until restarted — run"
        log_line "          'systemctl restart <unit>' (or let autoscale do it) to put the containment in force"
    fi
    return 0
}

do_apply_dropins() {
    local tmpd="" rc=0
    if [ "$PLATFORM" = "Darwin" ]; then
        err "REFUSING: --apply-dropins is LINUX-ONLY (drop-ins are a systemd mechanism) and this host is Darwin."
        return 1
    fi
    choose_systemd_target || return 1
    if [ -n "$ONLY_UNIT" ]; then
        case "$ONLY_UNIT" in
            */*|*[[:space:]]*) err "REFUSING: --unit '$ONLY_UNIT' contains '/' or whitespace — pass a unit NAME"; return 1 ;;
        esac
        # ⛔ FAIL CLOSED when the named unit's `.service` file does not exist. This is the defect where
        # a drop-in is written for a unit that never loads it: systemd only merges a `.d/` directory for
        # a unit it can load, so the containment is INERT while the file sits on disk looking installed.
        if [ ! -f "$UNIT_DIR/$ONLY_UNIT" ]; then
            err "REFUSING: --unit $ONLY_UNIT names no .service file in $UNIT_DIR."
            err "A drop-in under $UNIT_DIR/$ONLY_UNIT.d/ would be read by NOBODY — systemd merges"
            err "drop-ins only for a unit it can load. Either the name is wrong, or that unit is not"
            err "installed on this box."
            return 1
        fi
    fi
    tmpd="$(mktemp -d "${TMPDIR:-/tmp}/runner-orphans-dropin.XXXXXX")" || { err "cannot create a temp dir"; return 1; }
    stage_dropins "$tmpd" && apply_dropins 1 "$tmpd" "$ONLY_UNIT" || rc=1
    rm -rf "$tmpd"
    if [ "$NO_RELOAD" = "1" ]; then
        log_line "  reload: SKIPPED (--no-reload) — nothing is in force until a daemon-reload runs"
        return "$rc"
    fi
    if [ "$rc" -ne 0 ]; then
        err "not reloading: the drop-in write FAILED (above)"
        return "$rc"
    fi
    $SYSCTL daemon-reload >/dev/null 2>&1 || { err "$SYSCTL daemon-reload failed — the drop-ins are on disk but the manager has not re-read them"; return 1; }
    log_line "  reload: daemon-reload done — each runner unit picks the new cgroup up on its NEXT restart"
    return 0
}

do_status() {
    local rc=0 u="" cg="" under="" dropin="" ddir="" baseline="" ctrls="" cpu_ctrl="" mem_ctrl="" swap_ok="" n=0
    local en="" ac="" last_res="" last_st=""
    if [ "$PLATFORM" = "Darwin" ]; then
        log_line "platform=Darwin — these are LINUX systemd artifacts: NOT APPLICABLE here."
        log_line "  (This installer has no macOS half; see its header for why.)"
        return 0
    fi
    choose_systemd_target || return 1
    log_line "target=$TARGET dir=$UNIT_DIR"
    log_line "--- runner units and their cgroup ---"
    for u in "$UNIT_DIR"/actions.runner.*.service; do
        [ -f "$u" ] || continue
        n=$((n + 1))
        u="${u##*/}"
        u="${u%.service}"
        cg="$($SYSCTL show -p ControlGroup --value "$u" 2>/dev/null)" || cg=""
        ddir="$UNIT_DIR/$u.service.d"
        dropin="absent"
        [ -f "$ddir/$DROPIN_NAME" ] && dropin="present"
        baseline="absent"
        [ -f "$ddir/$BASELINE_NAME" ] && baseline="present"
        case "$cg" in
            *"$SLICE_NAME.slice"*) under="in-slice" ;;
            '') under="unreadable" ;;
            *) under="OUTSIDE-SLICE" ;;
        esac
        case "$under" in
            in-slice)
                log_line "  $u  cgroup=${cg:-<none>}  slice=OK  drop-in=$dropin $BASELINE_NAME=$baseline"
                [ "$dropin" = "present" ] || { err "the drop-in is MISSING for $u — the containment is NOT installed for it; run --apply-dropins"; rc=1; } ;;
            OUTSIDE-SLICE)
                log_line "  $u  cgroup=$cg  slice=PENDING-RESTART  drop-in=$dropin $BASELINE_NAME=$baseline"
                err "  PENDING-RESTART: $u runs OUTSIDE $SLICE_NAME.slice. The drop-in may well be installed —"
                err "  it takes effect only when the unit is (re)started, and this unit has not been since."
                err "  CONTAINMENT IS NOT IN FORCE for it. Run: systemctl restart $u"
                rc=1 ;;
            *)
                log_line "  $u  cgroup=<unreadable>  slice=UNKNOWN  drop-in=$dropin $BASELINE_NAME=$baseline"
                err "  $u's cgroup could not be read — an unreadable answer is not a clean one"
                rc=1 ;;
        esac
        if [ "$baseline" != "present" ]; then
            err "$BASELINE_NAME is MISSING for $u — run --apply-dropins"
            rc=1
        fi
    done
    if [ "$n" -le 0 ]; then
        # ⛔ THIS IS rc=1, NOT A NOTE (#4428 review). The question `--status` answers is "is the
        # containment IN FORCE on this box", and an empty runner population is not a yes: no drop-in can
        # exist, no slice can own anything, and a `--unit-dir` that is merely MIS-SET (units migrated to
        # another directory) reads exactly like a healthy box. `apply_dropins` already refuses the same
        # population outright; a read-only verb that answers green where the mutating verb refuses is the
        # false-PASS shape this installer exists to remove. "Nothing to contain" is not "contained".
        err "no actions.runner.*.service in $UNIT_DIR — there is no runner unit on this box for the containment to apply to, so this is NOT a 'contained' answer"
        err "  (if runners ARE installed here, $UNIT_DIR is not where their units live — check --unit-dir)"
        rc=1
    fi
    log_line "--- cgroup v2 capability (an INERT ceiling is named, not assumed) ---"
    ctrls=""
    ctrls="$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null)" || ctrls=""
    cpu_ctrl="no"; mem_ctrl="no"
    case " $ctrls " in *" cpu "*) cpu_ctrl="yes" ;; esac
    case " $ctrls " in *" memory "*) mem_ctrl="yes" ;; esac
    # ⛔ ONE EXPANSION, NOT TWO. Writing `${ctrls:+ $ctrls}${ctrls:-<unreadable>}` prints a NON-empty
    # value TWICE (the `:-` arm only substitutes when empty) — measured here as a doubled controller
    # list that read like the box had two of everything.
    log_line "  cgroup.controllers: ${ctrls:-<unreadable>}"
    if [ "$cpu_ctrl" = "yes" ] && [ "$mem_ctrl" = "yes" ]; then
        log_line "  CPUQuota=/MemoryHigh=/MemoryMax=: ENFORCEABLE (cpu and memory controllers present)"
    else
        err "  ⚠️  cpu=$cpu_ctrl memory=$mem_ctrl — CPUQuota=/MemoryHigh=/MemoryMax= are INERT on this box:"
        err "      the slice loads and reads healthy while enforcing nothing. Enable the controller, or"
        err "      treat the ceiling as documentation rather than a limit."
        rc=1
    fi
    if [ -f /sys/fs/cgroup/memory.swap.max ]; then
        swap_ok="yes"
    else
        swap_ok="no"
    fi
    log_line "  memory.swap.max: $swap_ok$([ "$swap_ok" = "no" ] && printf ' — MemorySwapMax= is INERT (no swap accounting in this cgroup tree)')"
    log_line "--- schedule ---"
    en="$($SYSCTL is-enabled "$UNIT_NAME.timer" 2>/dev/null)" || en=""
    ac="$($SYSCTL is-active "$UNIT_NAME.timer" 2>/dev/null)" || ac=""
    log_line "  $UNIT_NAME.timer enabled=${en:-unknown} active=${ac:-unknown}"
    case "${en:-}${ac:-}" in
        *enabled*active*) : ;;
        *) err "the reaper timer is NOT enabled+active — this box is not being reaped"; rc=1 ;;
    esac
    last_res="$($SYSCTL show -p Result --value "$UNIT_NAME.service" 2>/dev/null)" || last_res=""
    last_st="$($SYSCTL show -p ExecMainStatus --value "$UNIT_NAME.service" 2>/dev/null)" || last_st=""
    log_line "  $UNIT_NAME.service last_result=${last_res:-unknown} last_exit=${last_st:-unknown}"
    # 3 (could not census), 4 (survivors) and 78 (interpreter too old) are the RED outcomes in BOTH
    # modes; 0 is clean; 5 only exists on a --report-only render, where it means "here is the work".
    case "${last_st:-}" in
        ''|0|5) : ;;
        *) err "the last reaper pass exited ${last_st} (result=${last_res:-?}) — the box is NOT being reaped cleanly"; rc=1 ;;
    esac
    return "$rc"
}

do_uninstall() {
    local removed=0 u="" ddir="" name="" n=0
    if [ "$PLATFORM" = "Darwin" ]; then
        log_line "platform=Darwin — nothing to remove here (these artifacts are LINUX-only)."
        return 0
    fi
    choose_systemd_target || return 1
    $SYSCTL disable --now "$UNIT_NAME.timer" >/dev/null 2>&1 || true
    $SYSCTL disable --now "$UNIT_NAME.service" >/dev/null 2>&1 || true
    as_root rm -f "$UNIT_DIR/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.timer" "$UNIT_DIR/$SLICE_NAME.slice" \
        || { err "cannot remove the unit files from $UNIT_DIR (target=$TARGET)"; return 1; }
    # Remove only the two files owned by this installer.
    if [ "$REMOVE_DROPINS" = "1" ]; then
        for u in "$UNIT_DIR"/actions.runner.*.service; do
            [ -f "$u" ] || continue
            n=$((n + 1))
            ddir="$UNIT_DIR/${u##*/}.d"
            for name in "${DROPIN_NAMES[@]}"; do
                [ -e "$ddir/$name" ] || [ -L "$ddir/$name" ] || continue
                as_root rm -f "$ddir/$name" || { err "cannot remove $ddir/$name (target=$TARGET)"; return 1; }
                log_line "  drop-in: removed $ddir/$name"
            done
            as_root rmdir --ignore-fail-on-non-empty "$ddir" 2>/dev/null || true
        done
        if [ "$n" -le 0 ]; then
            err "NOTE: no actions.runner.*.service found — nothing to remove a drop-in FROM"
        fi
    else
        log_line "  drop-in: LEFT IN PLACE ($BASELINE_NAME and $DROPIN_NAME) — pass --remove-dropins to remove them."
        log_line "           ⛔ It stays installed on purpose: the containment is the half that stops the"
        log_line "           NEXT leak, and removing the reaper while leaving every live runner leaking would"
        log_line "           be the worse state. --remove-dropins reverts both halves."
    fi
    $SYSCTL daemon-reload >/dev/null 2>&1 || true
    # ⛔ A REMOVAL IS NOT DONE BECAUSE `rm` RETURNED. Prove the files are gone; "uninstalled" over a
    # surviving unit file is the shape where the next daemon-reload resurrects an armed timer.
    for u in "$UNIT_DIR/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.timer" "$UNIT_DIR/$SLICE_NAME.slice"; do
        if [ -e "$u" ]; then
            err "NOT reporting this as uninstalled — $u is STILL PRESENT (target=$TARGET)"
            return 1
        fi
    done
    removed=1
    log_line "uninstalled $UNIT_NAME + $SLICE_NAME from $UNIT_DIR (target=$TARGET, dropins-removed=$REMOVE_DROPINS, verified=$removed)"
    log_line "  NOTE: processes those runners already leaked are STILL RUNNING if the reaper had not yet"
    log_line "        collected them — this removes the owner, it does not reap what leaked."
    return 0
}

case "$MODE" in
    install)   do_install ;;
    dropins)   do_apply_dropins ;;
    status)    do_status ;;
    uninstall) do_uninstall ;;
    *) err "unknown mode '$MODE'"; usage ;;
esac
exit $?
