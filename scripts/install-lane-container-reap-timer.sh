#!/usr/bin/env bash
# install-lane-container-reap-timer.sh — put the per-lane test-DB container reaper on the box's clock,
# on BOTH platforms (agent-infra#3372).
#
# ⛔ THE DEFECT THIS EXISTS FOR. `scripts/orchestrator-harness/lane-container-reap.sh` owns the
# three-proof deletion policy for the containers a lane's test run leaves behind (`fdb-lane-*`, `*-pg`,
# `*-fdb`, `falkordb-<N>-*`, `tortoise-ci-*`). NOTHING SCHEDULED IT — zero callers, zero systemd units,
# zero launchd plists — so they accumulated indefinitely: MEASURED 2026-12, 51 `fdb-lane-*` containers
# left on ONE Mac over 7 days. This installer puts that pass on the platform's own scheduler. It does
# NOT re-implement any part of the policy: the three proofs, the 14400 s age floor, the protected-name
# list and the lock all stay in the reaper.
#
# ⛔ ARMING IS THE OWNER'S DECISION, AND IT WAS MADE (#3372, matching the #2032 disk-reaper precedent).
# The general rule (#1678, owner ruling 2026-10-11) is that deletion tools ship DRY-RUN and arming is a
# separate, dated, reversible step. This feature was explicitly instructed to run unattended, so
# `--install` renders the mode flag as APPLY and the arming is VISIBLE in the installed artifact — never
# hidden in an environment default. Reversal needs no hand-edit of an installed file:
#     install-lane-container-reap-timer.sh --report-only      # re-installs the same artifact, disarmed
#     install-lane-container-reap-timer.sh --disarm           # the same verb, spelled for its purpose
#     install-lane-container-reap-timer.sh --uninstall        # removes the schedule entirely
# and, if this installer is unavailable, the platform's own:
#     systemctl disable --now eldato-lane-container-reap.timer
#     launchctl bootout gui/$(id -u)/com.eldato.lane-container-reap
# ⛔ `--dry-run` IS *NOT* A DISARM. It renders and PRINTS the artifact, writes nothing, creates no
# directory and touches no scheduler, so an operator who reads it as "stop reaping" would get exit 0 over
# an unchanged, still-armed timer. PREVIEW is `--dry-run`; DISARM is `--report-only`.
#
# ⛔ `--uninstall` VERIFIES the job is gone. A file removed while the LOADED job keeps firing is not an
# uninstall, and on the launchd side the job survives until logout unless bootout really took — so the
# label is re-read, never assumed.
#
# INSTALL TARGETS. systemd, tried in this order, and the reason is named in the output:
#   1. a SYSTEM unit via passwordless sudo (/etc/systemd/system) — a cell's normal shape; the service
#      runs as the invoking user, so the reaper reads that user's Docker socket and checkouts.
#   2. a USER unit (~/.config/systemd/user) when systemd's user manager answers — but only with
#      lingering, which is CHECKED: a user timer without it fires while you are logged in and never
#      again (an inert enforcer that prints green).
#   3. nothing — a loud FAILURE naming the remedy, never a silent no-op.
# macOS has exactly one: a LaunchAgent in the user's GUI domain, started through the checkout's own
# interpreter because macOS TCC is per-binary (a launchd-spawned bash cannot read a script under
# ~/Documents, and a launchd-spawned git cannot read a repo there).
#
# Usage:
#   install-lane-container-reap-timer.sh [--install] [--dry-run] [--report-only|--disarm]
#                                       [--status] [--uninstall] [--ci-only] [--help]
#
#   --ci-only     install the STANDALONE CI RUNNER schedule: the unit runs the pass with `--ci-only`, so
#                 it judges only the `ci` container population (labelled `tortoise-ci-falkordb` /
#                 `tortoise-ci-postgres`, or named `falkordb-6673-pw-*` / `falkordb-6673-legacy-*` /
#                 `tortoise-ci-*`) and never reads a checkout or a claim snapshot. Neither a repo nor the
#                 repo-slug resolver is resolved or rendered, so this works on a host that has neither
#                 (agent-infra#4435).
#
# Env seams (tests and unusual boxes):
#   CELL_HOME                the box's ONE home (default: DERIVED, scripts/lib/cell-home.sh). It is
#                            rendered as the unit's `Environment=HOME=` and as the base of the state dir,
#                            so the scheduled pass and its reader agree about one home.
#   LANE_CONTAINER_REAPER    the pass entry point to schedule (default: the farmed copy, else the
#                            checkout's). An explicitly set value that is not a readable file is REFUSED,
#                            never silently replaced by a different copy.
#   LANE_CONTAINER_REPO      the checkout the pass reads live worktree slugs from. ⛔ It has NO DEFAULT
#                            and is never taken from the current directory: an explicit value that is not
#                            a checkout is a REFUSAL (not a fall-through), and with none set the ordered
#                            candidates below are probed instead.
#   LANE_CONTAINER_STATE_DIR the record/log dir the unit exports (default $CELL_HOME/.pi/agent/state —
#                            the DERIVED home, so a unit never carries two homes)
#   BOUNDED_LIB              pin the bounded-execution helper (default: resolved beside the pass)
#   LANE_CONTAINER_REPO_SLUG_LIB  pin the repo-slug resolver (default: resolved beside the pass)
#   TEMPLATES_DIR            systemd template dir (default: the checkout's templates/systemd)
#   LAUNCHD_TEMPLATES_DIR    plist template dir (default: templates/launchd/container-reap)
#   SYSTEMD_UNIT_DIR         install dir OVERRIDE (tests: a temp dir, with SYSTEMCTL a shim)
#   LAUNCHD_AGENTS_DIR       LaunchAgents dir OVERRIDE (tests: a temp dir, with LAUNCHCTL a shim)
#   ELDATO_PLATFORM          override `uname -s` (tests render the Darwin artifact on any host)
#   ELDATO_LAUNCHER_PY       the interpreter a launchd job is started with (TCC; see above)
#   ELDATO_LAUNCHER          the TCC launcher script (default: pi-reap-worktrees-launchd.py)
#   ELDATO_ALLOW_TEST_HOME   bypass the synthetic-HOME guard on Darwin (tests only; #446)
#   SYSTEMCTL / LAUNCHCTL / SUDO  the tools to call / probe (tests: shims)
#
# Exit codes: 0 ok · 1 failure (named) · 2 usage · 78 the cell home could not be derived.
set -uo pipefail

# ── THE ONE HOME (agent-infra#3453) — DERIVED, never defaulted to a legacy path ─────────────────────
# ⛔ THIS INSTALLER RENDERS A UNIT'S `Environment=HOME=`, so it is one of the renderers the box's
# one-home rule is about: a unit that exported the invoking shell's `HOME` would make the scheduled pass
# resolve its state dir, its Docker credential and its checkouts under a home nothing else on the box
# uses. The rule lives in `scripts/lib/cell-home.sh`; this is the same consumer shape
# `install-harness-apply-timer.sh` carries, and `scripts/lib/cell-home.test.sh` grades it.
CELL_HOME_LIB=""
# ⛔ THE SELF PATH COUNTS ONLY WHEN IT NAMES THIS FILE — see `lib/cell-home.sh` §CONSUMERS.
_SELF="${BASH_SOURCE[0]:-}"; [ -f "$_SELF" ] || _SELF=""     # under `bash -s` $0 is literally `bash` -> `.`
if [ -n "$_SELF" ]; then
  _SELF_DIR="$(cd "$(dirname "$_SELF")" 2>/dev/null && pwd -P)"
  for _cand in "$_SELF_DIR/lib/cell-home.sh" "$_SELF_DIR/../lib/cell-home.sh"; do
    [ -r "$_cand" ] && { CELL_HOME_LIB="$_cand"; break; }
  done
fi
if [ -n "$CELL_HOME_LIB" ]; then . "$CELL_HOME_LIB"; CELL_HOME="$(cell_home_resolve)"; else CELL_HOME="${CELL_HOME:-${HOME:-}}"; fi
# ⛔ AN EMPTY CELL_HOME IS NOT A HOME — it is the FILESYSTEM ROOT, and it is rendered into the unit.
[ -n "$CELL_HOME" ] || { printf '%s: FATAL: %s is not readable and neither CELL_HOME nor HOME is set — refusing to default the cell home (agent-infra#3453)\n' "${0##*/}" "${CELL_HOME_LIB:-lib/cell-home.sh}" >&2; exit 78; }

INFRA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd -P)"
if [ -z "${TEMPLATES_DIR:-}" ]; then
    # ⛔ THE CHECKOUT THAT SHIPS THIS INSTALLER WINS OVER AN AMBIENT $AGENT_INFRA_PATH: a checkout is the
    # authority for its own templates, and taking an older checkout's artifact would install a unit that
    # runs a pass it was not written against. A FARMED copy has no `../templates` beside it, so it falls
    # through to $AGENT_INFRA_PATH — which is exactly why that candidate is here.
    for _cand in "$INFRA_ROOT/templates/systemd" "${AGENT_INFRA_PATH:-}/templates/systemd" \
                 "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)/templates/systemd"; do
        [ -n "$_cand" ] && [ -d "$_cand" ] && { TEMPLATES_DIR="$_cand"; break; }
    done
fi
TEMPLATES_DIR="${TEMPLATES_DIR:-$INFRA_ROOT/templates/systemd}"
# ⛔ THE PLIST LIVES OUTSIDE `templates/launchd/` ON PURPOSE: install-launchd.sh installs EVERY
# `templates/launchd/*.plist` with no arguments and a different placeholder set, so a copy there would
# render with placeholders unresolved, be SKIPPED with a warning, and the box would silently have no
# scheduled pass. Same reason templates/launchd/{reaper,harness-apply}/ exist.
if [ -z "${LAUNCHD_TEMPLATES_DIR:-}" ]; then
    for _cand in "$INFRA_ROOT/templates/launchd/container-reap" \
                 "${AGENT_INFRA_PATH:-}/templates/launchd/container-reap" \
                 "${TEMPLATES_DIR%/systemd}/launchd/container-reap"; do
        [ -n "$_cand" ] && [ -d "$_cand" ] && { LAUNCHD_TEMPLATES_DIR="$_cand"; break; }
    done
fi
LAUNCHD_TEMPLATES_DIR="${LAUNCHD_TEMPLATES_DIR:-$INFRA_ROOT/templates/launchd/container-reap}"
PLATFORM="${ELDATO_PLATFORM:-$(uname -s 2>/dev/null || printf 'unknown')}"
# ⛔ THE STATE DIR IS DERIVED FROM THE SAME HOME THE UNIT EXPORTS. One unit, one home: a record dir taken
# from the invoking shell while `Environment=HOME=` came from the derivation would put the pass's record
# where nobody — this verb, `fleet-health.py`, an operator — looks.
STATE_DIR="${LANE_CONTAINER_STATE_DIR:-${CELL_HOME:?CELL_HOME is required}/.pi/agent/state}"
# The orchestrator root the pass resolves its claim snapshot under, derived from the same home so the
# artifact cannot disagree with `Environment=HOME=`.
O_DIR="$CELL_HOME/orchestrator"
UNIT_NAME="eldato-lane-container-reap"
# ⛔ THE SIBLING SPELLING IS LOAD-BEARING (`install-launchd.test.sh` §18 reads the label out of
# `LABEL="com.eldato.${UNIT_NAME#eldato-}"` + `UNIT_NAME="eldato-…"`): one name, two spellings, derived
# from each other so they cannot drift into two drifting names for one job.
LABEL="com.eldato.${UNIT_NAME#eldato-}"
STATUS_FILE="${LANE_CONTAINER_STATUS:-$STATE_DIR/lane-container-reap.status}"
# The arming decision, in ONE place, rendered into whichever artifact this platform uses.
MODE_FLAG="--apply"
# ⛔ `--ci-only` IS ITS OWN MODE, NOT A VARIANT OF THE REPO ONE (agent-infra#4435). A standalone CI runner
# VM (such as the local `pi-runner`) has no orchestrator checkout and no claims snapshot, so the scheduled
# pass there must judge only the `ci` container population. Strictly explicit: nothing derives it.
CI_ONLY=0

err() { printf '%s: %s\n' "${0##*/}" "$*" >&2; }
log_line() { printf '%s\n' "$*"; }

help_text() {
    local line n=0 seen=0
    # ⛔ NO EXTERNAL PRODUCER: `sed -n "2,Np" "$0"` reads the file through `$0`, which a static discard
    # guard cannot resolve, and a piped start has no file at all. A builtin read loop answers the same
    # question with no producer and no pipe, and it finds the header by its own sentinel so adding a line
    # cannot truncate `--help`.
    [ -r "$0" ] || { err "cannot read my own header (a piped start has no file) — invoke this FILE: 'bash $(basename "${BASH_SOURCE[0]:-$0}") --help'"; return 2; }
    while IFS= read -r line; do
        n=$((n + 1))
        [ "$n" = 1 ] && continue
        case "$line" in
            'set -uo pipefail'*) seen=1; break ;;
            '#'*) printf '%s\n' "${line#\# }" ;;
            '') printf '\n' ;;
            *) break ;;
        esac
    done <"$0"
    [ "$seen" = 1 ] || { err "could not find the header sentinel ('set -uo pipefail') in $0"; return 2; }
    return 0
}
usage() { help_text; exit 2; }

# ── resolve the pass ────────────────────────────────────────────────────────────────────────────────
# The FARMED copy first (that is what a cell has after `pi-bootstrap/setup.sh`, and a unit pointing at a
# worktree checkout would break the day that worktree is reaped). ⛔ THE FARM UNDER THE CELL'S OWN HOME
# COMES BEFORE THE INVOKING SHELL'S: a `cmux vm exec` start has `HOME=/home/ubuntu` while the farm every
# unit runs from is under $CELL_HOME.
REAPER=""
if [ -n "${LANE_CONTAINER_REAPER:-}" ] && [ ! -f "$LANE_CONTAINER_REAPER" ]; then
    err "REFUSING: \$LANE_CONTAINER_REAPER is '$LANE_CONTAINER_REAPER' but that is not a regular file — a unit pointing at a DIFFERENT copy of the reaper would run a delete policy nobody installed"
    exit 2
fi
for cand in "${LANE_CONTAINER_REAPER:-}" "$CELL_HOME/.pi/agent/scripts/lane-container-reap.sh" \
            "${HOME:-}/.pi/agent/scripts/lane-container-reap.sh" \
            "$INFRA_ROOT/scripts/orchestrator-harness/lane-container-reap.sh"; do
    [ -n "$cand" ] || continue
    [ -f "$cand" ] && { REAPER="$cand"; break; }
done

# ── resolve the pinned helpers ──────────────────────────────────────────────────────────────────────
# ⛔ A PIN THAT IS EXPLICITLY SET BUT MISSING IS A REFUSAL, never a silent fall-through: the operator
# asked for one copy of the helper, and quietly scheduling a different one is the shape this whole family
# of installers exists to prevent. Both are rendered into the artifacts because the launchd path pipes the
# pass into `bash -s` (no BASH_SOURCE) and a farmed pass has no sibling `lib/` either.
normalize_path() { # <path> -> the resolved physical path, or empty when it does not exist
    local p="${1:-}"
    [ -n "$p" ] || return 1
    case "$p" in /*) : ;; *) return 1 ;; esac
    [ -e "$p" ] || return 1
    ( cd "$(dirname "$p")" 2>/dev/null && printf '%s/%s\n' "$(pwd -P)" "$(basename "$p")" )
}

BOUNDED_LIB_PATH=""
if [ -n "${BOUNDED_LIB:-}" ]; then
    BOUNDED_LIB_PATH="$(normalize_path "$BOUNDED_LIB")" || BOUNDED_LIB_PATH=""
    [ -n "$BOUNDED_LIB_PATH" ] || { err "REFUSING: \$BOUNDED_LIB is '$BOUNDED_LIB' but that is not a readable file — the scheduled pass would refuse at startup on every tick"; exit 2; }
else
    for cand in "${REAPER:+${REAPER%/*}/lib/bounded.sh}" "${REAPER:+${REAPER%/*}/../lib/bounded.sh}" \
                "$CELL_HOME/.pi/agent/scripts/lib/bounded.sh" "$INFRA_ROOT/scripts/lib/bounded.sh"; do
        [ -n "$cand" ] || continue
        BOUNDED_LIB_PATH="$(normalize_path "$cand")" || BOUNDED_LIB_PATH=""
        [ -n "$BOUNDED_LIB_PATH" ] && break
    done
fi
REPO_SLUG_LIB_PATH=""
# ⛔ RESOLVED LAZILY, NOT AT TOP LEVEL (agent-infra#4435). A standalone runner host has no orchestrator
# checkout and no resolver, and `--ci-only` never sources one — so resolving it at load time made the mode
# unusable on exactly the host it exists for. The refusal (a pin that is set but unreadable) is unchanged
# for every path that actually uses the resolver.
resolve_repo_slug_lib() {
    local cand
    REPO_SLUG_LIB_PATH=""
    if [ -n "${LANE_CONTAINER_REPO_SLUG_LIB:-}" ]; then
        REPO_SLUG_LIB_PATH="$(normalize_path "$LANE_CONTAINER_REPO_SLUG_LIB")" || REPO_SLUG_LIB_PATH=""
        [ -n "$REPO_SLUG_LIB_PATH" ] || { err "REFUSING: \$LANE_CONTAINER_REPO_SLUG_LIB is '$LANE_CONTAINER_REPO_SLUG_LIB' but that is not a readable file — the pass would fail closed on every tick"; exit 2; }
        return 0
    fi
    for cand in "${REAPER:+${REAPER%/*}/repo-slug.sh}" \
                "$CELL_HOME/.pi/agent/scripts/repo-slug.sh" \
                "$INFRA_ROOT/scripts/orchestrator-harness/repo-slug.sh"; do
        [ -n "$cand" ] || continue
        REPO_SLUG_LIB_PATH="$(normalize_path "$cand")" || REPO_SLUG_LIB_PATH=""
        [ -n "$REPO_SLUG_LIB_PATH" ] && break
    done
    return 0
}

# ── resolve the checkout the pass reads live worktrees from ─────────────────────────────────────────
# ⛔ IT IS RESOLVED, NEVER DEFAULTED (agent-infra#1974). A per-script default points every other box at a
# path it does not have, and `$PWD` under launchd is `/` — a real directory that is not a checkout. So:
# an EXPLICIT `LANE_CONTAINER_REPO` is authoritative and a bad one is a REFUSAL; otherwise each candidate
# must PROVE it is a checkout with `rev-parse --git-dir`. Absolute-only, because a bare `owner/repo` slug
# (which the ambient `$REPO` sometimes carries) is not a path. `$AGENT_INFRA_PATH` and `$PWD` are never
# candidates: they are the harness and the shell, not the repo whose lanes own the containers.
resolve_target_repo() {
    local cand listed=""
    TARGET_REPO=""
    if [ -n "${LANE_CONTAINER_REPO:-}" ]; then
        if [ ! -d "$LANE_CONTAINER_REPO" ] || ! git -C "$LANE_CONTAINER_REPO" rev-parse --git-dir >/dev/null 2>&1; then
            err "REFUSING: \$LANE_CONTAINER_REPO is '$LANE_CONTAINER_REPO' but that is not a git checkout — an explicitly pinned repo is never replaced by a guess, so this is the fault to fix"
            return 1
        fi
        TARGET_REPO="$LANE_CONTAINER_REPO"
        return 0
    fi
    for cand in "${TORTOISE_REPO:-}" "${TORTOISE_HOME:-}" "${WORKDIR:-}" "${REPO:-}"; do
        [ -n "$cand" ] || continue
        listed="$listed $cand"
        case "$cand" in
            /*) : ;;
            *) err "WARNING: ignoring repo candidate '$cand' — not an absolute path, so a unit cannot use it"; continue ;;
        esac
        [ -d "$cand" ] || continue
        if ! git -C "$cand" rev-parse --git-dir >/dev/null 2>&1; then
            err "WARNING: ignoring repo candidate '$cand' — git cannot use it here, so the pass could not read live worktree slugs from it"
            continue
        fi
        TARGET_REPO="$cand"
        return 0
    done
    err "REFUSING: no git checkout resolved for \$LANE_CONTAINER_REPO (probed:${listed:- none}). The pass reads live worktree slugs to avoid deleting a container a lane is still using, so a unit without one either reaps nothing or reaps blindly. Set LANE_CONTAINER_REPO=<checkout>."
    return 1
}
TARGET_REPO=""

# A path the scheduler can actually execute. systemd resolves a relative ExecStart argument against the
# UNIT's working directory (not this shell's), so a relative value is a permanent 127 that `[ -f ]`
# cannot tell from a working install.
is_absolute_path() { case "$1" in /*) return 0 ;; *) return 1 ;; esac; }

# ── refuse to install a unit that points into transient scratch space ───────────────────────────────
# MEASURED on the disk-reaper installer (2026-10-18, pi-cell-2/-3): a harness ran it with
# HOME=/tmp/tmp.XXXX/bg/home and no unit-dir override, so the unit's entry point named a directory that
# was deleted before the first tick. Every pass then exited 127 while `list-timers` showed the job as
# scheduled and healthy — an inert enforcer produced by the INSTALLER.
#
# ⛔ NORMALISE FIRST: macOS sets TMPDIR with a TRAILING SLASH, so a naive prefix test misses the very path
# it exists to refuse.
is_transient_scratch() {
    local p="$1" t t2
    [ -n "$p" ] || return 1
    p="$(printf '%s' "$p" | tr -s '/')"
    case "$p" in
        /tmp/tmp.?*|/var/tmp/tmp.?*|/private/tmp/tmp.?*|/private/var/tmp/tmp.?*) return 0 ;;
        /var/folders/*/*/T/tmp.?*|/private/var/folders/*/*/T/tmp.?*) return 0 ;;
    esac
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

is_real_systemd_dir() {
    case "$(printf '%s' "${1:-}" | tr -s '/')" in
        /etc/systemd*|/usr/lib/systemd*|/lib/systemd*|/run/systemd*) return 0 ;;
    esac
    return 1
}

refuse_transient_target() {
    local t="${TARGET:-scheduled}" bad="" v p skip=0
    # ⛔ UNDER `--ci-only` NEITHER THE CHECKOUT NOR THE RESOLVER IS NEEDED (agent-infra#4435): the mode
    # judges only the `ci` population, proved against `Runner.Worker` liveness, so a unit that names
    # neither is complete rather than degraded.
    if [ "$CI_ONLY" = "1" ]; then
        :
    else
        resolve_target_repo || return 1
        resolve_repo_slug_lib
    fi
    # The pass is the artifact; without it nothing runs at all, so this REFUSES (and names the remedy)
    # BEFORE the value checks below — a missing pass reported as "PASS '' is not an absolute path" sends
    # an operator hunting a path bug.
    if [ -z "$REAPER" ] || [ ! -f "$REAPER" ] || [ ! -r "$REAPER" ]; then
        err "REFUSING: no lane-container-reap.sh resolved (looked at \$LANE_CONTAINER_REAPER, $CELL_HOME/.pi/agent/scripts, \$HOME/.pi/agent/scripts, $INFRA_ROOT/scripts/orchestrator-harness) — a unit that cannot run is worse than none. Farm it first: bash pi-bootstrap/setup.sh"
        return 1
    fi
    for v in "REAPER=$REAPER" "CELL_HOME=$CELL_HOME" "STATE_DIR=$STATE_DIR" "O=$O_DIR" "REPO=$TARGET_REPO"; do
        p="${v#*=}"
        # An EMPTY value is only permitted where the mode says the value is not used at all.
        [ "$CI_ONLY" = "1" ] && [ "${v%%=*}" = "REPO" ] && continue
        is_absolute_path "$p" || {
            err "REFUSING: ${v%%=*} '$p' is not an absolute path — systemd resolves ExecStart against the unit's working directory, so the pass would exit 127 every tick"
            return 1
        }
    done
    # ⛔ THE BYPASS IS SCOPED TO THE HEURISTIC. A scratch SYSTEMD_UNIT_DIR (the documented test seam)
    # skips the scratch CHECK and nothing else — it must never short-circuit the existence checks.
    if [ -n "${SYSTEMD_UNIT_DIR:-}" ] && ! is_real_systemd_dir "$SYSTEMD_UNIT_DIR"; then skip=1; fi
    if [ "$skip" != 1 ]; then
        is_transient_scratch "$REAPER"     && bad="REAPER=$REAPER"
        is_transient_scratch "$CELL_HOME"  && bad="${bad:+$bad; }CELL_HOME=$CELL_HOME"
        is_transient_scratch "$STATE_DIR"  && bad="${bad:+$bad; }STATE_DIR=$STATE_DIR"
        is_transient_scratch "$TARGET_REPO" && bad="${bad:+$bad; }REPO=$TARGET_REPO"
    fi
    if [ -n "$bad" ]; then
        err "REFUSING a $t install rendered from transient scratch space: $bad"
        err "The unit would point at a directory deleted before the first tick, so every pass exits 127"
        err "while 'list-timers' shows the job as scheduled — the inert-enforcer shape this installer"
        err "must never create (agent-infra#2032, measured on pi-cell-2/-3)."
        err "Re-run from the box's real HOME (a login shell or cloud-cell-bringup.sh), or set"
        err "SYSTEMD_UNIT_DIR to a scratch dir when this is a test."
        return 1
    fi
    # ⛔ EVERY SUBSTITUTED VALUE GOES THROUGH `sed`, WHERE A BACKSLASH IS AN ESCAPE. Measured on the
    # disk-reaper installer: `s|{{HOME}}|/tmp/a\b|` rendered `/tmp/ab`, exit 0, no `{{` left for the
    # post-render guard, and the unit pointed at a path that does not exist.
    for v in "HOME=$CELL_HOME" "PATH=$PATH" "STATE_DIR=$STATE_DIR" "O=$O_DIR" "REAPER=$REAPER" \
             "REPO=$TARGET_REPO" "BOUNDED_LIB=$BOUNDED_LIB_PATH" "REPO_SLUG_LIB=$REPO_SLUG_LIB_PATH"; do
        case "${v%%=*}" in REPO|REPO_SLUG_LIB) [ "$CI_ONLY" = "1" ] && continue ;; esac
        case "${v#*=}" in
            *\\*) err "REFUSING: ${v%%=*} contains a backslash — the artifact is rendered with sed, where a backslash is an escape, so the rendered path would silently differ from the real one"; return 1 ;;
        esac
    done
    # The state dir must be writable BY THE SERVICE USER, or every pass fails closed on its record.
    # ⛔ `--dry-run` MUST NOT CREATE IT: the preview would then write to the filesystem it is only
    # supposed to describe.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ -e "$STATE_DIR" ] && [ ! -w "$STATE_DIR" ]; then
            err "REFUSING: state dir '$STATE_DIR' exists and is not writable by $(id -un) — every pass would fail to record"; return 1
        fi
        [ -e "$STATE_DIR" ] || log_line "dry-run: would create the state dir $STATE_DIR"
    elif ! mkdir -p "$STATE_DIR" 2>/dev/null || [ ! -w "$STATE_DIR" ]; then
        err "REFUSING: state dir '$STATE_DIR' is not writable by $(id -un) — every pass would fail to record"; return 1
    fi
    return 0
}

# The whitespace rule is a SYSTEMD rule (unquoted Environment=/ExecStart= values are split), not a
# launchd one (a plist value is a `<string>` of its own). It needs $TARGET, so it runs AFTER choose_target.
refuse_systemd_unsafe_values() {
    local v
    [ "${TARGET:-}" = "launchd" ] && return 0
    for v in "HOME=$CELL_HOME" "PATH=$PATH" "STATE_DIR=$STATE_DIR" "O=$O_DIR" "REAPER=$REAPER" \
             "REPO=$TARGET_REPO" "BOUNDED_LIB=$BOUNDED_LIB_PATH" "REPO_SLUG_LIB=$REPO_SLUG_LIB_PATH"; do
        case "${v%%=*}" in REPO|REPO_SLUG_LIB) [ "$CI_ONLY" = "1" ] && continue ;; esac
        case "${v#*=}" in
            *[[:space:]]*) err "REFUSING: ${v%%=*} contains whitespace — systemd splits the rendered unit on it, so it would never run"; return 1 ;;
        esac
    done
    return 0
}

# XML-escape a value for the plist AND for `sed`'s replacement half. `&` expands to the whole match in a
# sed replacement and is the XML entity introducer; a backslash starts an escape. An unescaped `&` makes
# the plist MALFORMED, and launchd then refuses it.
xml_sed_repl() {
    printf '%s' "$1" \
        | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
        | sed -e 's/[&\\|]/\\&/g'
}

render() { # render <template> <dest> [unit-home]
    # ⛔ THE THIRD ARGUMENT IS THE UNIT'S `HOME`, AND BOTH BRANCHES PASS THE DERIVED ONE. A unit that
    # exported the invoking shell's home is the split the box's one-home rule forbids. `$HOME` survives
    # only as the fallback for a caller that forgets the argument.
    local tpl="$1" dest="$2" _unit_home="${3:-$HOME}"
    # ⛔ `{{REPO}}` / `{{REPO_SLUG_LIB}}` ARE SUBSTITUTED ONLY WHEN THE MODE HAS A VALUE FOR THEM
    # (agent-infra#4435). The `--ci-only` path drops those lines from the template BEFORE rendering, so
    # leaving the substitutions in would silently paper over a placeholder the transform missed — whereas
    # omitting them makes the post-render `grep -q '{{'` refuse it, which is the fail-closed direction.
    set -- \
        -e "s|{{USER}}|$(xml_sed_repl "$(id -un)")|g" \
        -e "s|{{HOME}}|$(xml_sed_repl "$_unit_home")|g" \
        -e "s|{{PATH}}|$(xml_sed_repl "$PATH")|g" \
        -e "s|{{O}}|$(xml_sed_repl "$O_DIR")|g" \
        -e "s|{{STATE_DIR}}|$(xml_sed_repl "$STATE_DIR")|g" \
        -e "s|{{REAPER}}|$(xml_sed_repl "$REAPER")|g" \
        -e "s|{{BOUNDED_LIB}}|$(xml_sed_repl "$BOUNDED_LIB_PATH")|g" \
        -e "s|{{MODE_FLAG}}|$(xml_sed_repl "$MODE_FLAG")|g" \
        -e "s|{{EXEC_FLAGS}}|$(xml_sed_repl "${EXEC_FLAGS:-$MODE_FLAG}")|g" \
        -e "s|{{LABEL}}|$LABEL|g" \
        -e "s|{{PY_BIN}}|$(xml_sed_repl "${PY_BIN:-}")|g" \
        -e "s|{{LAUNCHER}}|$(xml_sed_repl "${LAUNCHER:-}")|g"
    if [ "$CI_ONLY" = "1" ]; then
        :
    else
        set -- "$@" \
            -e "s|{{REPO}}|$(xml_sed_repl "$TARGET_REPO")|g" \
            -e "s|{{REPO_SLUG_LIB}}|$(xml_sed_repl "$REPO_SLUG_LIB_PATH")|g"
    fi
    sed "$@" "$tpl" >"$dest" || return 1
    grep -q '{{' "$dest" && { err "unresolved placeholder in $tpl"; grep -n '{{' "$dest" >&2; return 1; }
    return 0
}

# A rendered plist launchd cannot parse must not be installed: `bootstrap` would refuse it AFTER the
# artifact is installed, and the failure then reads like a scheduler problem.
plist_is_valid() {
    local f="$1"
    if command -v plutil >/dev/null 2>&1; then
        plutil -lint "$f" >/dev/null 2>&1 && return 0
        return 1
    fi
    command -v python3 >/dev/null 2>&1 || return 0   # no parser available: do not invent a refusal
    python3 -c 'import sys,xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$f" >/dev/null 2>&1
}

# On Darwin the rendered PATH keeps the standard system directories and DROPS anything under the user's
# Documents tree: a launchd job that inherited such a directory either cannot read it (TCC) or would run a
# shim the box only means for an interactive shell.
compose_darwin_path() {
    local base="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" out="" e
    for e in $(printf '%s' "$base" | tr ':' ' ') $(printf '%s' "${PATH:-}" | tr ':' ' '); do
        [ -n "$e" ] || continue
        case "$e" in
            /*) : ;;
            *) continue ;;
        esac
        case "$e" in
            "${HOME%/}/Documents"|"${HOME%/}/Documents/"*) continue ;;
        esac
        case ":$out:" in *":$e:"*) continue ;; esac
        out="${out:+$out:}$e"
    done
    printf '%s\n' "$out"
}

# The binary that holds TCC access is the checkout's own interpreter; no interpreter or no launcher is a
# REFUSAL, never a degraded `bash` job that would fail closed every hour.
resolve_launcher() {
    local cand
    PY_BIN="${ELDATO_LAUNCHER_PY:-}"
    if [ -z "$PY_BIN" ]; then
        for cand in "${TARGET_REPO:+$TARGET_REPO/.venv/bin/python}" "${AGENT_INFRA_PATH:-}/.venv/bin/python" \
                    "${CELL_HOME:-}/.pi/agent/.venv/bin/python" "${HOME:-}/.pi/agent/.venv/bin/python"; do
            [ -n "$cand" ] && [ -x "$cand" ] && { PY_BIN="$cand"; break; }
        done
    fi
    if [ -z "$PY_BIN" ]; then
        PY_BIN="$(command -v python3 2>/dev/null || true)"
        [ -n "$PY_BIN" ] && err "WARNING: no checkout .venv/bin/python resolved — the job will run with $PY_BIN. If this box's repos are under ~/Documents, pin the checkout's interpreter with ELDATO_LAUNCHER_PY=<repo>/.venv/bin/python (TCC is per-binary)."
    fi
    [ -n "$PY_BIN" ] || { err "REFUSING: no interpreter resolved for the launchd job — set ELDATO_LAUNCHER_PY to the checkout's .venv/bin/python, the binary that holds the TCC access this pass needs"; return 1; }
    [ -x "$PY_BIN" ] || { err "REFUSING: the launchd interpreter '$PY_BIN' is not executable"; return 1; }
    LAUNCHER="${ELDATO_LAUNCHER:-}"
    if [ -z "$LAUNCHER" ]; then
        for cand in "${CELL_HOME:-}/.pi/agent/scripts/pi-reap-worktrees-launchd.py" \
                    "${TARGET_REPO:+$TARGET_REPO/.venv/bin/pi-reap-worktrees-launchd.py}" \
                    "$INFRA_ROOT/scripts/pi-reap-worktrees-launchd.py"; do
            [ -n "$cand" ] && [ -f "$cand" ] && { LAUNCHER="$cand"; break; }
        done
    fi
    [ -n "$LAUNCHER" ] && [ -f "$LAUNCHER" ] || { err "REFUSING: the launchd TCC launcher (pi-reap-worktrees-launchd.py) was not found beside the pass, under the cell home, or in $INFRA_ROOT/scripts — without it the pass cannot read a script or a repo under ~/Documents, so every tick would fail closed while the job reads healthy"; return 1; }
    return 0
}

# ── the synthetic-HOME guard (#446) ──────────────────────────────────────────────────────────────────
# ⛔ IT RUNS FIRST, BEFORE `resolve_launcher`, `refuse_transient_target`, `mkdir -p` OR ANY `launchctl`
# CALL. A run whose HOME is not the real login home registers a job whose plist path dies with the test —
# the measured #446 shape: `com.eldato.provider-latency-tripline` left pointing at a deleted
# `pi-setup-test.*/home` path, runs=0, dead through the #413 incident window.
#
# ⛔ AND ITS REFUSAL MESSAGE MUST NOT CONTAIN THE SIBLING INSTALLER'S SENTENCE. `pi-bootstrap`'s
# no-nesting suite counts occurrences of `refusing to manage launchd jobs` and requires the count to equal
# the number of setup runs; a second surface printing it would double the tally and red a suite that is
# about a different installer. The wording here is deliberately its own.
refuse_synthetic_home() {
    local real_home=""
    [ "$PLATFORM" = "Darwin" ] || return 0
    [ "${ELDATO_ALLOW_TEST_HOME:-}" = "1" ] && return 0
    # The documented test seam: BOTH a non-real LaunchAgents dir AND a non-default launchctl. One of the
    # two is an ordinary operator override, and skipping the guard for it would reopen #446.
    if [ -n "${LAUNCHD_AGENTS_DIR:-}" ] && [ "${LAUNCHD_AGENTS_DIR%/}" != "${HOME%/}/Library/LaunchAgents" ] \
       && [ "${LAUNCHCTL:-launchctl}" != "launchctl" ]; then
        return 0
    fi
    # `sed` (not awk $2): an NFSHomeDirectory value can contain spaces. No dscl (a Linux CI rendering the
    # Darwin artifact) means the real home is unknown, and then the guard SKIPS rather than guess.
    real_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p' | head -1 || true)"
    [ -n "$real_home" ] || return 0
    # Trailing-slash normalised: macOS paths acquire them from `$TMPDIR`-derived values.
    [ "${HOME%/}" = "${real_home%/}" ] && return 0
    err "skipping lane-container-reap launchd install under synthetic HOME: HOME=${HOME%/} is not the real home (${real_home%/})."
    err "       A run under a throwaway HOME registers a job whose plist path disappears with it (#446)."
    err "       Tests: set ELDATO_ALLOW_TEST_HOME=1 with a launchctl shim, or pass BOTH a temp"
    err "       LAUNCHD_AGENTS_DIR and a non-default LAUNCHCTL."
    return 1
}

# ── choose a target ─────────────────────────────────────────────────────────────────────────────────
TARGET=""; UNIT_DIR=""; SC=""
choose_target() {
    if [ "$PLATFORM" = "Darwin" ]; then
        TARGET="launchd"
        UNIT_DIR="${LAUNCHD_AGENTS_DIR:-${HOME:?HOME is required}/Library/LaunchAgents}"
        SC="${LAUNCHCTL:-launchctl}"
        return 0
    fi
    if [ -n "${SYSTEMD_UNIT_DIR:-}" ]; then
        TARGET="override"; UNIT_DIR="$SYSTEMD_UNIT_DIR"; SC="${SYSTEMCTL:-systemctl}"
        return 0
    fi
    # ⛔ `${SUDO+x}` DISTINGUISHES UNSET FROM SET-TO-EMPTY, so the documented `SUDO=` seam ("do not probe
    # for a system scope") means what it says. And the SCOPE FLAG SURVIVES A PIN: a pinned shim used alone
    # would enable against the SYSTEM manager while the unit was written to ~/.config/systemd/user.
    if [ -z "${SUDO+x}" ] && sudo -n true >/dev/null 2>&1; then
        TARGET="system"; UNIT_DIR="/etc/systemd/system"; SC="${SYSTEMCTL:-sudo -n systemctl}"
        return 0
    fi
    if [ -n "${SUDO+x}" ] && { [ -z "$SUDO" ] || $SUDO true >/dev/null 2>&1; }; then
        TARGET="system"; UNIT_DIR="/etc/systemd/system"; SC="${SYSTEMCTL:-${SUDO:+$SUDO }systemctl}"
        return 0
    fi
    if systemctl --user show-environment >/dev/null 2>&1; then
        TARGET="user"; UNIT_DIR="$HOME/.config/systemd/user"; SC="${SYSTEMCTL:-systemctl} --user"
        return 0
    fi
    return 1
}

# ── actions ────────────────────────────────────────────────────────────────────────────────────────
do_install() {
    [ -n "$REAPER" ] || { err "lane-container-reap.sh not found — looked at \$LANE_CONTAINER_REAPER, $CELL_HOME/.pi/agent/scripts, \$HOME/.pi/agent/scripts and $INFRA_ROOT/scripts/orchestrator-harness. Farm it first: bash pi-bootstrap/setup.sh"; return 1; }
    # ⛔ THE #446 GUARD IS THE FIRST THING A DARWIN MUTATION DOES (see refuse_synthetic_home). A
    # `--dry-run` is NOT a mutation — it registers nothing, so it is deliberately NOT gated: refusing a
    # preview is a false block, and the spec's own list is the four verbs that touch the scheduler.
    if [ "${DRY_RUN:-0}" != "1" ]; then refuse_synthetic_home || return 1; fi
    if [ "$PLATFORM" = "Darwin" ]; then do_install_launchd; else do_install_systemd; fi
}

do_install_systemd() {
    local src_svc="$TEMPLATES_DIR/$UNIT_NAME.service" src_tim="$TEMPLATES_DIR/$UNIT_NAME.timer"
    local tmpd changed=0 linger=""
    [ -f "$src_svc" ] && [ -f "$src_tim" ] || { err "templates missing under $TEMPLATES_DIR (need $UNIT_NAME.service and $UNIT_NAME.timer)"; return 1; }
    # ⛔ A ROOT INSTALL LOOKS AFTER ROOT'S STATE, NOT THE LANES'. `{{USER}}` is `id -un`, so
    # `sudo bash install-lane-container-reap-timer.sh --install` would render `User=root` with root's
    # home and root's Docker socket — while the lane user's containers are never examined. WHAT THIS
    # REFUSES: an invocation that ARRIVED THROUGH SUDO (SUDO_USER set). A genuine root shell has no
    # SUDO_USER and is not refused.
    if [ "$(id -u)" = "0" ] && [ -n "${SUDO_USER:-}" ]; then
        err "REFUSING to install as root (SUDO_USER=$SUDO_USER): the unit would run as root and examine root's Docker socket, not $SUDO_USER's."
        err "Run it as the user that owns the lanes:  sudo -u $SUDO_USER -H bash $0 --install"
        return 1
    fi
    # ⛔ THE SCRATCH/PASS/STATE GUARDS RUN BEFORE TARGET SELECTION: a box whose HOME is transient scratch
    # must be told THAT, not "no scheduler available".
    refuse_transient_target || return 1
    choose_target || { err "no scheduler available: no passwordless sudo for a system unit, and no systemd user manager. Install by hand, or give the box sudo. NOT silently skipping — containers that are never reaped are the accumulation this exists to stop."; return 1; }
    refuse_systemd_unsafe_values || return 1

    tmpd="$(mktemp -d "${TMPDIR:-/tmp}/lane-container-reap-unit.XXXXXX")" || { err "cannot create a temp dir"; return 1; }
    # ⛔ THE `--ci-only` TRANSFORM HAPPENS ON A COPY, BEFORE `render()` (agent-infra#4435). Dropping the
    # `LANE_CONTAINER_REPO*` lines here — rather than substituting them with empty values — is what makes
    # `render`'s post-render `grep -q '{{'` a real check: a template line the transform missed still
    # carries its placeholder and is refused.
    local src_svc_use="$src_svc"
    if [ "$CI_ONLY" = "1" ]; then
        src_svc_use="$tmpd/$UNIT_NAME.service.tpl"
        awk '!/^Environment=LANE_CONTAINER_REPO=/ && !/^Environment=LANE_CONTAINER_REPO_SLUG_LIB=/' "$src_svc" > "$src_svc_use" \
            || { rm -rf "$tmpd"; return 1; }
    fi
    render "$src_svc_use" "$tmpd/$UNIT_NAME.service" "$CELL_HOME" || { rm -rf "$tmpd"; return 1; }
    render "$src_tim" "$tmpd/$UNIT_NAME.timer" || { rm -rf "$tmpd"; return 1; }
    # A USER unit may not carry User= (systemd rejects it).
    if [ "$TARGET" = "user" ]; then
        sed -i.bak '/^User=/d' "$tmpd/$UNIT_NAME.service" && rm -f "$tmpd/$UNIT_NAME.service.bak"
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_line "dry-run: would install to $UNIT_DIR (target=$TARGET) and enable $UNIT_NAME.timer"
        log_line "dry-run: mode flag rendered is $MODE_FLAG (the arming decision is in the artifact, nothing was written)"
        log_line "--- $UNIT_NAME.service ---"; sed 's/^/  /' "$tmpd/$UNIT_NAME.service"
        log_line "--- $UNIT_NAME.timer ---"; sed 's/^/  /' "$tmpd/$UNIT_NAME.timer"
        rm -rf "$tmpd"
        return 0
    fi

    # Install only when the rendered BYTES differ. `changed=0` is the idempotence this suite asserts. The
    # reload + `enable --now` still run on EVERY install, deliberately: they are idempotent, they cost
    # nothing on an unchanged unit, and they are what re-arms a timer somebody disabled by hand.
    cmp -s "$tmpd/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.service" || changed=1
    cmp -s "$tmpd/$UNIT_NAME.timer" "$UNIT_DIR/$UNIT_NAME.timer" || changed=1
    mkdir -p "$UNIT_DIR" 2>/dev/null || true
    # ⛔ THE FILE OP FOLLOWS THE TARGET, NOT $SUDO: `TARGET=user` is reachable only when the sudo probe
    # FAILED, so routing a user install through sudo asks it to do what it just refused.
    case "$TARGET" in
        override) cp -f "$tmpd/$UNIT_NAME.service" "$tmpd/$UNIT_NAME.timer" "$UNIT_DIR/" || { err "copy failed"; rm -rf "$tmpd"; return 1; } ;;
        user)     install -m 0644 "$tmpd/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.service" \
                       && install -m 0644 "$tmpd/$UNIT_NAME.timer" "$UNIT_DIR/$UNIT_NAME.timer" \
                       || { err "install failed writing $UNIT_DIR (target=user, no sudo needed)"; rm -rf "$tmpd"; return 1; } ;;
        *)        ${SUDO-sudo -n} install -m 0644 "$tmpd/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.service" \
                       && ${SUDO-sudo -n} install -m 0644 "$tmpd/$UNIT_NAME.timer" "$UNIT_DIR/$UNIT_NAME.timer" \
                       || { err "install failed (target=$TARGET, dir=$UNIT_DIR)"; rm -rf "$tmpd"; return 1; } ;;
    esac
    rm -rf "$tmpd"

    $SC daemon-reload >/dev/null 2>&1 || { err "daemon-reload failed"; return 1; }
    $SC enable --now "$UNIT_NAME.timer" || { err "could not enable/start $UNIT_NAME.timer"; return 1; }

    # ⛔ A USER UNIT WITHOUT LINGERING IS AN INERT ENFORCER THAT PRINTS GREEN: `user@.service` stops when
    # the user's last session ends, so `enable --now` succeeds, `--status` says `active`, and the timer
    # never fires again. Checked, not assumed.
    if [ "$TARGET" = "user" ]; then
        linger="$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)"
        if [ "$linger" != "yes" ]; then
            loginctl enable-linger "$(id -un)" >/dev/null 2>&1 || true
            linger="$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)"
        fi
        if [ "$linger" != "yes" ]; then
            err "REFUSING to report this as installed: a USER timer cannot fire after your session ends"
            err "without lingering (loginctl show-user $(id -un) -p Linger -> '${linger:-unknown}')."
            err "Enable it, then re-run:  sudo loginctl enable-linger $(id -un)"
            return 1
        fi
        log_line "  linger: enabled (the user timer survives logout)"
    fi

    log_line "installed: target=$TARGET dir=$UNIT_DIR changed=$changed mode=$MODE_FLAG"
    log_line "  pass:   $REAPER"
    if [ "$CI_ONLY" = "1" ]; then
        log_line "  scope:  ci-only (no repo)"
    else
        log_line "  repo:   $TARGET_REPO"
    fi
    log_line "  home:   $CELL_HOME"
    log_line "  every:  hourly"
    log_line "  record: $STATUS_FILE"
    if $SC is-enabled "$UNIT_NAME.timer" >/dev/null 2>&1; then
        log_line "  timer:  enabled"
    else
        err "timer is NOT enabled after install — the containers will not be reaped unattended"; return 1
    fi
    return 0
}

do_install_launchd() {
    local src_plist="$LAUNCHD_TEMPLATES_DIR/$LABEL.plist"
    local tmpd changed=0 loaded=0
    [ -f "$src_plist" ] || { err "plist template missing: $src_plist (set LAUNCHD_TEMPLATES_DIR)"; return 1; }
    choose_target || { err "no scheduler available"; return 1; }
    # ⛔ THE RENDERED PATH IS COMPOSED BEFORE THE VALUE GUARDS RUN, so the guard grades the value that
    # actually reaches the plist. A launchd job inherits none of a login shell's rc files, and a shim dir
    # the box only means for an interactive shell is not a PATH a scheduled sweep should carry.
    PATH="$(compose_darwin_path)"
    # ⛔ THE CHECKOUT IS RESOLVED BEFORE THE INTERPRETER (`refuse_transient_target` does it), because the
    # interpreter this job must run is the CHECKOUT's own — TCC is per-binary. Probing for an interpreter
    # before the repo existed meant the resolved checkout's `.venv/bin/python` was never a candidate, so a
    # Mac whose repos live under ~/Documents installed a job that fails closed every hour while
    # `launchctl list` shows it healthy.
    refuse_transient_target || return 1
    resolve_launcher || return 1

    tmpd="$(mktemp -d "${TMPDIR:-/tmp}/lane-container-reap-plist.XXXXXX")" || { err "cannot create a temp dir"; return 1; }
    # ⛔ THE `--ci-only` TRANSFORM IS A PAIRED-LINE REWRITE ON A TEMP COPY, BEFORE `render()`
    # (agent-infra#4435). The plist keeps `<string>{{MODE_FLAG}}</string>` as its OWN element so
    # `unit_is_armed()` and fleet-health can read the arming decision off a `<string>` argument; adding
    # `--ci-only` therefore has to replace the `--repo`/`{{REPO}}` PAIR with one `--ci-only` element (a
    # plist is an argument VECTOR — an extra `<string>` would become an extra argv word), and drop the two
    # `LANE_CONTAINER_REPO*` key/value pairs the mode has no value for.
    local src_plist_use="$src_plist"
    if [ "$CI_ONLY" = "1" ]; then
        src_plist_use="$tmpd/$LABEL.plist.tpl"
        awk '
            {
                if ($0 ~ /<string>--repo<\/string>[ \t]*$/) {
                    if ((getline nxt) > 0) { printf "        <string>--ci-only</string>\n" }
                    next
                }
                if ($0 ~ /<key>LANE_CONTAINER_REPO<\/key>[ \t]*$/ || $0 ~ /<key>LANE_CONTAINER_REPO_SLUG_LIB<\/key>[ \t]*$/) {
                    if ((getline nxt) > 0) { }
                    next
                }
                print
            }
        ' "$src_plist" > "$src_plist_use" || { rm -rf "$tmpd"; return 1; }
    fi
    render "$src_plist_use" "$tmpd/$LABEL.plist" "$CELL_HOME" || { rm -rf "$tmpd"; return 1; }
    # ⛔ A PLIST THAT DOES NOT PARSE IS NOT INSTALLED. A placeholder inside an XML comment renders a
    # doubled dash into it, which is forbidden there — the disk-reaper installer measured exactly this,
    # and the box silently had no job while the installer said OK.
    plist_is_valid "$tmpd/$LABEL.plist" || {
        err "REFUSING: the rendered plist is not well-formed XML — launchd would refuse it and this box would have no scheduled pass"
        err "  rendered: $tmpd/$LABEL.plist"
        if command -v python3 >/dev/null 2>&1; then
            python3 -c 'import sys,xml.etree.ElementTree as ET
try:
    ET.parse(sys.argv[1])
except ET.ParseError as e:
    print("  parser: %s" % e, file=sys.stderr)' "$tmpd/$LABEL.plist" || true
        fi
        rm -rf "$tmpd"; return 1
    }

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_line "dry-run: would install to $UNIT_DIR (target=$TARGET) and bootstrap $LABEL"
        log_line "dry-run: mode flag rendered is $MODE_FLAG (the arming decision is in the artifact, nothing was written)"
        log_line "--- $LABEL.plist ---"; sed 's/^/  /' "$tmpd/$LABEL.plist"
        rm -rf "$tmpd"
        return 0
    fi

    cmp -s "$tmpd/$LABEL.plist" "$UNIT_DIR/$LABEL.plist" || changed=1
    mkdir -p "$UNIT_DIR" 2>/dev/null || { err "cannot create $UNIT_DIR"; rm -rf "$tmpd"; return 1; }
    cp -f "$tmpd/$LABEL.plist" "$UNIT_DIR/$LABEL.plist" || { err "copy failed"; rm -rf "$tmpd"; return 1; }
    rm -rf "$tmpd"

    # Only re-bootstrap when the bytes moved or the job is not loaded. The loaded test matches the WHOLE
    # label (last field), never a substring: a `…-old` job must not satisfy it.
    $SC list 2>/dev/null | awk -v l="$LABEL" '$NF==l {found=1} END{exit !found}' && loaded=1
    if [ "$changed" = 1 ] || [ "$loaded" = 0 ]; then
        $SC bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
        $SC bootstrap "gui/$(id -u)" "$UNIT_DIR/$LABEL.plist" >/dev/null 2>&1 \
            || $SC load -w "$UNIT_DIR/$LABEL.plist" >/dev/null 2>&1 \
            || { err "could not bootstrap $LABEL from $UNIT_DIR/$LABEL.plist — the containers will NOT be reaped unattended"; return 1; }
    fi

    log_line "installed: target=$TARGET dir=$UNIT_DIR changed=$changed mode=$MODE_FLAG"
    log_line "  launch: $PY_BIN $LAUNCHER --script $REAPER"
    if [ "$CI_ONLY" = "1" ]; then
        log_line "  scope:  ci-only (no repo)"
    else
        log_line "  repo:   $TARGET_REPO"
    fi
    log_line "  home:   $CELL_HOME"
    log_line "  every:  hourly"
    log_line "  record: $STATUS_FILE"
    if $SC list 2>/dev/null | awk -v l="$LABEL" '$NF==l {found=1} END{exit !found}'; then
        log_line "  agent:  loaded"
    else
        err "agent $LABEL is NOT loaded after install — the containers will not be reaped unattended"; return 1
    fi
    return 0
}

# unit_is_armed — 0 when the INSTALLED artifact carries `--apply`, 1 when it carries none, 2 when it
# cannot be read. The installment's own mode, not the record's: see check_status_record.
# unit_path — the installed artifact this target owns (one derivation, so the reader and the refusal
# message can never name two different files).
unit_path() {
    if [ "$TARGET" = "launchd" ]; then printf '%s' "$UNIT_DIR/$LABEL.plist"; else printf '%s' "$UNIT_DIR/$UNIT_NAME.service"; fi
}

unit_is_armed() {
    local f line
    f="$(unit_path)"
    [ -r "$f" ] || return 2
    # ⛔ PARSE THE LINE THAT DECIDES, NOT THE WHOLE FILE (review round 2): both artifacts DOCUMENT
    # `--apply` in their headers, so a substring test over the file certifies a DISARMED unit as armed on
    # the strength of its own prose. systemd: the `ExecStart=` line. launchd: a `<string>` ARGUMENT (an
    # XML comment may say anything).
    if [ "$TARGET" = "launchd" ]; then
        grep -q -E '<string>[[:space:]]*--apply[[:space:]]*</string>' "$f" 2>/dev/null && return 0
        return 1
    fi
    line="$(grep -m1 '^ExecStart=' "$f" 2>/dev/null)"
    case "$line" in *--apply*) return 0 ;; esac
    return 1
}

# One `key=value` per line, the shape every reader of this family parses (the reaper writes it, this verb
# reads it). `substr` rather than a `-F=` split because `detail=` values may contain `=`.
status_kv() { # <key>
    [ -f "$STATUS_FILE" ] || return 1
    awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$STATUS_FILE" 2>/dev/null
}

# ⛔ THE PASS RECORD IS THE THIRD LEG, AND THE ONLY ONE THAT CAN SEE A PASS THAT RAN AND FAILED. The
# scheduler can be armed while every pass refuses: the record carries the exit code and the pass's own
# verdict, so "the timer is loaded" is never mistaken for "containers are being reaped".
# ALLOW-LIST polarity on the code, exactly as the unit's SuccessExitStatus: 0 ok and 6 lock-deferred are
# green; ANY other value — including one this script has never heard of — is RED.
STALE_SECONDS=7200
check_status_record() {
    local epoch at rc ok mode detail age now armed_rc
    if [ ! -f "$STATUS_FILE" ] || [ ! -s "$STATUS_FILE" ]; then
        log_line "status=never"
        # ⛔ `status=never` IS BENIGN ONLY WHEN THE SCHEDULER SAYS NOTHING IS WRONG. A fresh install has
        # no record until the first tick, and failing readiness there would red every bring-up that
        # installs this. It is a FAILURE when the job has already run and exited badly: that is a pass
        # refusing before it can write anything, and the scheduler's own last exit is the only witness.
        case "${1:-}" in
            ''|-|0|6|unknown) log_line "note=no pass has completed yet (the first tick has not run)"; return 0 ;;
            *) err "the scheduler's last run exited $1 and no pass record exists — the pass is refusing before it can record anything"; return 1 ;;
        esac
    fi
    epoch="$(status_kv epoch)"
    at="$(status_kv at)"
    rc="$(status_kv rc)"
    ok="$(status_kv ok)"
    mode="$(status_kv mode)"
    detail="$(status_kv detail)"
    log_line "record: at=${at:-unknown} rc=${rc:-unknown} ok=${ok:-unknown} mode=${mode:-unknown}"
    log_line "record: candidates=$(status_kv candidates) removed=$(status_kv removed) kept=$(status_kv kept) abstained=$(status_kv abstained) failed=$(status_kv failed) watchdog=$(status_kv watchdog)"
    log_line "record: detail=${detail:-unknown}"
    case "${epoch:-}" in
        ''|*[!0-9]*) err "the pass record carries no readable epoch= (got '${epoch:-}') — cannot tell a fresh record from a stale one"; return 1 ;;
    esac
    now="$(date +%s)"
    # `10#` so a zero-padded epoch is decimal, not octal (bash arithmetic would read `0012` as 10).
    age=$(( now - 10#$epoch ))
    # A record from the FUTURE is an alarm, not a very fresh one: it means a clock jump or a hand-edited
    # file, and reading it as fresh would hide a reaper that has not run since.
    if [ "$age" -lt 0 ]; then
        err "the pass record is dated ${age#-}s in the FUTURE (epoch=$epoch) — the clock moved, so freshness here means nothing"; return 1
    fi
    if [ "$age" -gt "$STALE_SECONDS" ]; then
        err "the last pass is STALE (${age}s ago, bound ${STALE_SECONDS}s) — the schedule is not running: ${detail:-no detail}"
        return 1
    fi
    case "${rc:-}" in
        0|6) : ;;
        *) err "the last pass exited ${rc:-unknown} (${detail:-no detail}) — a human must look; see $STATE_DIR/lane-container-reap.log"; return 1 ;;
    esac
    # ⛔ A DISARMED INSTALLED UNIT IS NOT `pass=ok` — AND THE UNIT IS WHAT DECIDES (review rounds 1+2).
    # `--report-only`/`--disarm` re-render the same artifact with --dry-run, and every later pass then
    # writes a self-consistent `rc=0 ok=1` record while deleting nothing. ⛔ BUT THE RECORD'S `mode=` IS
    # NOT THAT SIGNAL: `lane-container-reap.sh` with NO flags is a dry run by design, so an operator
    # diagnosing one container by hand writes `mode=dry-run` into the record of a perfectly armed box —
    # a record-based verdict then fails `--status` and `cloud-cell-bringup.sh` refuses the cell for up
    # to the staleness bound. The installed artifact answers what the SCHEDULE will do.
    unit_is_armed; armed_rc=$?
    case "$armed_rc" in
        0) : ;;
        1) err "the installed unit is DISARMED (no --apply in it): the schedule will reap NOTHING until it is re-armed — bash $0 --install"; return 1 ;;
        # ⛔ "PRESENT BUT UNREADABLE" IS NOT "ARMED" (review round 3). The installed=/loaded= checks
        # above refuse an ABSENT artifact, and on launchd `loaded=yes` comes from `systemctl`/`launchctl`
        # output that never reads the plist body — so swallowing this arm certified an unreadable unit as
        # armed, turning the one signal this verb exists to sharpen into a green.
        *) err "the installed unit exists but cannot be READ ($(unit_path)) — cannot tell whether it is armed, which is not the same as armed; fix its permissions or re-run $0 --install"; return 1 ;;
    esac
    log_line "pass=ok"
    return 0
}

do_status() {
    local loaded=0 last="" trigger="" exec_ts="" exec_main="" enabled="" active="" show_rc=0
    choose_target || { err "no scheduler available"; return 1; }
    log_line "target=$TARGET dir=$UNIT_DIR"
    if [ "$TARGET" = "launchd" ]; then
        $SC list 2>/dev/null | awk -v l="$LABEL" '$NF==l {found=1} END{exit !found}' && loaded=1
        if [ "$loaded" = 0 ]; then
            log_line "installed=no"
            [ -f "$UNIT_DIR/$LABEL.plist" ] && log_line "note=plist present at $UNIT_DIR/$LABEL.plist but the agent is NOT loaded"
            return 1
        fi
        # ⛔ A LOADED JOB IS NOT AN INSTALLED ONE. launchd keeps a job loaded after its plist is deleted,
        # and the PLIST is what comes back at the next login — so "installed=yes" read off the loaded list
        # alone certifies a box that stops reaping at the next logout.
        if [ ! -f "$UNIT_DIR/$LABEL.plist" ]; then
            log_line "installed=no"
            log_line "note=the job IS loaded but $UNIT_DIR/$LABEL.plist is missing — it will not come back at the next login; re-run --install"
            return 1
        fi
        log_line "installed=yes"
        log_line "loaded=yes"
        last="$($SC list 2>/dev/null | awk -v l="$LABEL" '$NF==l {print $2; exit}')"
        log_line "last_exit=${last:-unknown}"
        check_status_record "${last:-}"
        return $?
    fi
    # ⛔ NEVER REQUIRE NON-EMPTY `systemctl cat` STDOUT: shims (and `systemctl --user cat` on some
    # versions) answer with a status and no body. The witness is the call's SUCCESS, or — for an explicit
    # unit-dir override — the file the override names.
    if $SC cat "$UNIT_NAME.service" >/dev/null 2>&1 || [ -f "$UNIT_DIR/$UNIT_NAME.service" ]; then
        log_line "installed=yes"
    else
        log_line "installed=no"
        return 1
    fi
    enabled="$($SC is-enabled "$UNIT_NAME.timer" 2>/dev/null || echo no)"
    log_line "enabled=$enabled"
    # ⛔ ONLY `enabled`. A timer that is `static` has no [Install] section, so nothing links it into
    # timers.target and it is gone at the next boot — the exact inert-after-reboot state this gate exists
    # for.
    case "${enabled:-no}" in
        enabled) : ;;
        *) err "the timer is '${enabled:-no}', not enabled — it will not survive a reboot, so the containers stop being reaped"; return 1 ;;
    esac
    active="$($SC is-active "$UNIT_NAME.timer" 2>/dev/null || echo no)"
    log_line "timer_active=$active"
    log_line "next_run=$($SC list-timers --all --no-pager 2>/dev/null | awk -v u="$UNIT_NAME.timer" '$0 ~ u {print $1" "$2" "$3; exit}')"
    # ⛔ AN ENABLED-BUT-INACTIVE TIMER IS NOT A SCHEDULE. Returning 0 there would certify a box whose
    # containers are never reaped — the inert-enforcer shape, in the verb meant to detect it.
    case "${active:-}" in
        active|activating) : ;;
        *) err "the timer is '${active:-unknown}', not active — the containers will NOT be reaped unattended"; return 1 ;;
    esac
    if [ "$TARGET" = "user" ]; then
        local linger
        linger="$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)"
        log_line "linger=${linger:-unknown}"
        [ "$linger" = "yes" ] || { err "the user timer will NOT fire after this session ends (linger=${linger:-unknown}) — enable it: sudo loginctl enable-linger $(id -un)"; return 1; }
    fi
    # ⛔ A `show` THAT FAILED IS NOT A BENIGN LAST RUN. This is the window where a pass refuses at
    # startup: it writes no record, so the previous ok=1 record stays fresh and the service's own exit is
    # the only witness. Discarding that witness certified a box whose every tick had failed.
    trigger="$($SC show -p LastTriggerUSec --value "$UNIT_NAME.timer" 2>/dev/null)" || show_rc=1
    log_line "last_trigger=${trigger:-unknown}"
    exec_ts="$($SC show -p ExecMainExitTimestamp --value "$UNIT_NAME.service" 2>/dev/null)" || show_rc=1
    log_line "last_service_run=${exec_ts:-unknown}"
    exec_main="$($SC show -p ExecMainStatus --value "$UNIT_NAME.service" 2>/dev/null | tr -d '[:space:]')" || show_rc=1
    log_line "last_service_exit=${exec_main:-unknown}"
    if [ "$show_rc" -ne 0 ]; then
        err "cannot read the timer's last run (systemctl show refused) — cannot determine whether the pass is completing"; return 1
    fi
    check_status_record "${exec_main:-unknown}"
    return $?
}

do_uninstall() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_line "dry-run: would disable and remove the installed schedule (nothing was changed)"
        return 0
    fi
    refuse_synthetic_home || return 1
    choose_target || { err "no scheduler available"; return 1; }
    if [ "$TARGET" = "launchd" ]; then
        # ⛔ A DISARM IS NOT DONE BECAUSE `bootout` RETURNED: the plist can be gone while the LOADED job
        # keeps firing until logout. Prove the label is gone.
        $SC bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || $SC unload "$UNIT_DIR/$LABEL.plist" >/dev/null 2>&1 || true
        rm -f "$UNIT_DIR/$LABEL.plist"
        if $SC list 2>/dev/null | awk -v l="$LABEL" '$NF==l {found=1} END{exit !found}'; then
            err "$LABEL is STILL LOADED after bootout — it will keep firing; log out or reboot, or bootout gui/$(id -u)/$LABEL by hand"
            return 1
        fi
        log_line "uninstalled $LABEL from $UNIT_DIR (not loaded)"
        return 0
    fi
    $SC disable --now "$UNIT_NAME.timer" >/dev/null 2>&1 || true
    case "$TARGET" in
        user)     rm -f "$UNIT_DIR/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.timer" || { err "cannot remove the unit files from $UNIT_DIR (target=user)"; return 1; } ;;
        override) rm -f "$UNIT_DIR/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.timer" || { err "cannot remove the unit files from $UNIT_DIR (target=override)"; return 1; } ;;
        *)        ${SUDO-sudo -n} rm -f "$UNIT_DIR/$UNIT_NAME.service" "$UNIT_DIR/$UNIT_NAME.timer" || { err "cannot remove the unit files from $UNIT_DIR (target=system)"; return 1; } ;;
    esac
    $SC daemon-reload >/dev/null 2>&1 || true
    if [ -e "$UNIT_DIR/$UNIT_NAME.service" ] || [ -e "$UNIT_DIR/$UNIT_NAME.timer" ]; then
        err "NOT reporting this as uninstalled — the unit files are STILL PRESENT in $UNIT_DIR (target=$TARGET)"
        err "(an enabled timer here still fires the pass; remove them as the right user, then re-run)"
        return 1
    fi
    log_line "uninstalled $UNIT_NAME from $UNIT_DIR (target=$TARGET)"
    return 0
}

MODE=--install
while [ $# -gt 0 ]; do
    case "$1" in
        --install)      MODE=--install ;;
        --dry-run)      DRY_RUN=1 ;;
        # ⛔ THE DISARM RE-RENDERS THE SAME ARTIFACT. It never edits an installed file, so the next
        # `--install` puts the arming straight back and there is one place the decision lives.
        --report-only|--disarm) MODE=--install; MODE_FLAG="--dry-run" ;;
        --status)       MODE=--status ;;
        --uninstall)    MODE=--uninstall ;;
        --ci-only)      CI_ONLY=1 ;;
        --help|-h)      help_text; exit $? ;;
        *)              usage ;;
    esac
    shift
done
# ⛔ COMPUTED AFTER THE LOOP, SO `--ci-only --disarm` AND `--disarm --ci-only` AGREE (agent-infra#4435).
# Computing it at each flag site would make the flag order decide the rendered mode.
EXEC_FLAGS="$MODE_FLAG"
[ "$CI_ONLY" = "1" ] && EXEC_FLAGS="--ci-only $MODE_FLAG"

case "$MODE" in
    --install)   do_install ;;
    --status)    do_status ;;
    --uninstall) do_uninstall ;;
esac
