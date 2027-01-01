#!/usr/bin/env bash
# reap-docker.sh — reclaim the Docker disk classes NOTHING owns (class=docker, agent-infra#4165).
#
# ── THE MEASURED DEFECT ──────────────────────────────────────────────────────────────────────────
# `scripts/disk-reaper.sh` owned six FILESYSTEM classes and ZERO Docker ones. Measured across the
# five cloud cells on 2026-12-11, while `eldato-disk-reaper.timer` was armed and passing:
#
#   pi-cell-5   27.4 GB   LINKS=0 named `buildx_buildkit_builder-<uuid>_state` volumes (up to 7 GB
#                         each) — and `docker volume prune -f` reclaimed **0 B** on Docker 23+,
#                         because Docker 23 changed that verb to ANONYMOUS-only (which is why
#                         `--all` exists)
#   fleet       152 Docker volumes, 235 RUNNING containers, mostly `falkordb-6673-*` and
#               `buildx_buildkit_builder-*` leaked by finished/cancelled CI test jobs
#   pi-cell-4   3.4 GB unused images, 5.5 GB unused volumes, no pass, no record field, no verdict
#
# `verdict_uv/venv/worktree/duplicate_install/runner_work/runner_cache` appear in every
# `~/.pi/agent/state/disk-reaper.status`; there was NOTHING for Docker, so a reader could not tell
# "docker is fine" from "docker is not measured" — the no-owner class this file closes.
#
# ── WHY THIS IS NOT `docker system prune` IN A TIMER ─────────────────────────────────────────────
# The box carries 24+ ACTIVE containers the hour it was measured, and the shape that is safe and the
# shape that destroys data are ONE FLAG apart:
#   · `docker volume prune` (Docker 23+) removes ANONYMOUS unused volumes only — safe as a verb, but
#     it reclaims nothing on the population that actually leaked (NAMED buildx state volumes);
#   · `docker volume prune --all` removes NAMED unused volumes — a DATA-LOSS decision. It deletes the
#     volume behind a service that is merely stopped (#907 is the recorded instance of that class on
#     this estate: a FalkorDB with "no volume, no volume-backup").
# So the volumes this file touches are ARMED by default (`REAP_DOCKER_VOLUMES=1`; disarm with
# `--no-volumes` or `REAP_DOCKER_VOLUMES=0`) and EVEN THEN STRICTLY NAMED: only
# `buildx_buildkit_*_state` (BuildKit's own throwaway builder state) and, on a server ≥ 23.0, the
# daemon's own anonymous-only `volume prune`. There is no code path in this file that runs `volume
# prune --all`, and `is_protected_name` refuses every shared-DB name a second time even though the
# prefix match alone already excludes them.
#
# ── THE BOUNDARY WITH `lane-container-reap.sh` (#3372 / PR #4436) ───────────────────────────────
# That owner already owns the per-lane test-DB population — `fdb-lane-*`, `*-pg`, `*-fdb`,
# `falkordb-[0-9]*` (which covers `falkordb-6673-*`) and `tortoise-ci-*` — with a THREE-PROOF gate
# including open-PR claim verification. This file is strictly DISJOINT from it: it owns ONLY
#   · containers named `buildx_buildkit_builder-*`
#   · dangling volumes named `buildx_buildkit_*_state`
#   · (default-armed) the daemon's own ANONYMOUS volume prune on a ≥ 23.0 server (`--no-volumes` disarms)
#   · (opt-in by being over the size bound) aged unused images and aged BuildKit build cache
# Duplicating the DB population here would be a SECOND delete rule for a container the other owner
# proves — the one thing a reaper family must never have.
#
# ── THE ABSTENTION IS THE POINT (#2605 / #2606) ─────────────────────────────────────────────────
# A stopped daemon must never read as "nothing to reclaim". `docker info` failing is classified into
# FOUR distinct census states, and only ONE of them is benign:
#
#   absent                    no docker binary                     → census=absent, rc 0
#   daemon-stopped            daemon down, no data root on disk    → census=daemon-stopped, rc 0
#                             (macOS with Docker Desktop closed — the box really holds nothing)
#   daemon-stopped-bytes-     daemon down BUT the data root EXISTS  → census=daemon-stopped-bytes-present,
#     present                 (Linux: /var/lib/docker, 0755, so `cmux` can stat it) — the images are
#                             THERE and unmeasured → FAIL-CLOSED rc 3
#   unreadable                permission denied / timed out / any  → census=unreadable, FAIL-CLOSED rc 3
#                             other error
#
# ── THE SIX SAFETY PROPERTIES, each mutation-checked by `scripts/reap-docker.test.sh` ────────────
#   1. PREFIX + PROTECTED GATES. Nothing is a candidate unless its name matches the owner's strict
#      pattern; `is_protected_name` refuses the shared DBs and the lane-reaper's population again.
#   2. A ZERO/SENTINEL TIMESTAMP IS `unmeasurable`, NEVER "old". Go renders an unset time as
#      `0001-01-01T00:00:00Z`; `date` turns an empty string into nothing and a pre-2000 epoch into a
#      huge age. All three are rejected (fail-closed KEEP), and the count lands in `unmeasurable=`.
#   3. A LIVE HOLDER KEEPS ITS BUILD. A candidate whose container name, builder name or UUID token
#      appears in the process table is KEPT (`reason=live-process`).
#   4. THE PROBE IS RE-ASKED IMMEDIATELY BEFORE THE REMOVAL (TOCTOU). Classification is seconds old
#      even in a fast pass, and a `docker buildx build` that started inside that window must not lose
#      its builder. The re-probe reads a FRESH process table — not the frozen copy.
#   5. `--dry-run` RUNS ZERO `docker * prune` COMMANDS. Not "it prints instead of running": the verb
#      is not reached at all, so a dry run cannot reclaim bytes on a box by accident.
#   6. THE RECLAIM IS PARSED, NOT ASSUMED. `reclaimed_any` is 1 only when docker's own report carries
#      a NON-ZERO figure — `Total reclaimed space: 1.2GB` (image prune) or BuildKit's tab-separated
#      `Total:\t1.45GB` (builder prune) or a `Deleted Images:` line. `0B`, `0.0B`, `0 B` and `0` are
#      zero. `disk-reaper.sh` attributes a `df` delta ONLY when this file claims a reclaim, because a
#      `df` that moved while docker reclaimed nothing belongs to another process.
#
# ── EXIT CODES ──────────────────────────────────────────────────────────────────────────────────
#   0  the sweep ran; nothing is wrong (this INCLUDES a sweep with nothing to do, and an ABSTENTION
#      the box itself explains: `census=absent`, `census=daemon-stopped`)
#   2  usage / a garbage numeric seam (refused at startup, never defaulted)
#   3  FAIL-CLOSED — the daemon could not be asked, or the data root exists while the daemon is down,
#      or the process census could not be read, or the bounded-execution library is missing. Nothing
#      was removed.
#   4  a removal FAILED (`docker rm`/`docker volume rm`/a prune returned non-zero)
#   5  DRY RUN with work present (a dry run's whole job is to say so)
#
# ── SEAMS (every numeric one validated at startup; a garbage value is a REFUSAL, never a default) ─
#   REAP_DOCKER_BUILDX_MIN_AGE_SECONDS    an orphaned `buildx_buildkit_builder-*` container must be
#                                         at least this old (default 14400 = 4 h). Deliberately NOT
#                                         named `MIN_AGE`: that symbol belongs to
#                                         `lane-container-reap.sh`, and one name for two delete
#                                         policies is how they come to disagree.
#   REAP_DOCKER_VOLUME_MIN_AGE_SECONDS    same floor for a `buildx_buildkit_*_state` volume (4 h)
#   REAP_DOCKER_IMAGE_MIN_AGE_HOURS       `docker image prune --filter until=` (default 48)
#   REAP_DOCKER_CACHE_MIN_AGE_HOURS       `docker builder prune --filter until=` (default 48)
#   REAP_DOCKER_CMD_TIMEOUT_SECONDS       wall-clock bound on EVERY docker/ps probe (default 120)
#   REAP_DOCKER_ROOT_DIR                  the daemon's data root. UNSET = parse `"data-root"` from
#                                         /etc/docker/daemon.json when readable, else /var/lib/docker.
#                                         Set = authoritative (a test seam AND an operator pin).
#   REAP_DOCKER_VOLUMES                   0/1 — arm the volume arms (default 1, ARMED; 0 disarms)
#   REAP_DOCKER_BIN                       the client (default docker)
#   REAP_DOCKER_PS_BIN                    the process census (default ps)
#   REAP_DOCKER_NOW_EPOCH                 the clock (test seam; empty = `date +%s`)
set -uo pipefail

SCRIPT_NAME="reap-docker.sh"
CLASS_NAME="docker"

# ── bounded execution (#2046) — the same ONE resolver every owner in this family uses ────────────
# macOS ships no `timeout`, so a class that dies on a missing binary is the inert-enforcer shape this
# reaper exists to remove. A missing library is a REFUSAL at startup, never a pass that fails closed
# once per arm and reports a run.
SELF_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ]; then
    SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd)"
fi
BOUNDED_LIB="${BOUNDED_LIB:-}"
if [ -z "$BOUNDED_LIB" ]; then
    for _cand in "$SELF_DIR/lib/bounded.sh" "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
        [ -n "$_cand" ] || continue
        [ -f "$_cand" ] && { BOUNDED_LIB="$_cand"; break; }
    done
fi
if [ ! -f "$BOUNDED_LIB" ]; then
    printf '%s: FAIL-CLOSED at startup — the bounded-execution library is missing (%s); refusing to sweep without a wall-clock bound\n' \
        "$SCRIPT_NAME" "${BOUNDED_LIB:-not beside this script and not in ${HOME:-}/.pi/agent/scripts/lib/}" >&2
    exit 3
fi
# shellcheck source=lib/bounded.sh
. "$BOUNDED_LIB"
if [ "${TB_TIMEOUT_KIND:-}" = "invalid" ]; then
    printf '%s: FAIL-CLOSED at startup — TB_TIMEOUT_BIN=%s cannot be executed; refusing rather than probing unbounded\n' \
        "$SCRIPT_NAME" "${TB_TIMEOUT_BIN:-}" >&2
    exit 3
fi

# ── operands ────────────────────────────────────────────────────────────────────────────────────
REAP_DOCKER_BUILDX_MIN_AGE_SECONDS="${REAP_DOCKER_BUILDX_MIN_AGE_SECONDS:-14400}"
REAP_DOCKER_VOLUME_MIN_AGE_SECONDS="${REAP_DOCKER_VOLUME_MIN_AGE_SECONDS:-14400}"
REAP_DOCKER_IMAGE_MIN_AGE_HOURS="${REAP_DOCKER_IMAGE_MIN_AGE_HOURS:-48}"
REAP_DOCKER_CACHE_MIN_AGE_HOURS="${REAP_DOCKER_CACHE_MIN_AGE_HOURS:-48}"
REAP_DOCKER_CMD_TIMEOUT_SECONDS="${REAP_DOCKER_CMD_TIMEOUT_SECONDS:-120}"
DOCKER_BIN="${REAP_DOCKER_BIN:-docker}"
PS_BIN="${REAP_DOCKER_PS_BIN:-ps}"
NOW_EPOCH_PIN="${REAP_DOCKER_NOW_EPOCH:-}"
# ⛔ `-` NOT `:-` FOR THE ROOT: an EXPLICITLY set value (including the shipped default) is
# authoritative, and an EMPTY-unset one means "derive it". `${X:-/var/lib/docker}` would make the
# daemon.json read unreachable behind the default, which is the one thing that lets a box with a
# relocated data root report `daemon-stopped` while gigabytes sit in `/data/docker`.
ROOT_DIR_SEAM="${REAP_DOCKER_ROOT_DIR-}"
ROOT_DIR_SET=0
[ -n "${REAP_DOCKER_ROOT_DIR+set}" ] && ROOT_DIR_SET=1
DRY_RUN="${REAP_DOCKER_DRY_RUN:-1}"
VOLUMES="${REAP_DOCKER_VOLUMES:-1}"

usage() {
    sed -n '2,200p' "${BASH_SOURCE[0]}" 2>/dev/null | sed 's/^# \{0,1\}//' | sed -n '1,60p'
    printf '\nusage: %s [--dry-run|--apply] [--volumes|--no-volumes] [--help]\n' "$SCRIPT_NAME"
    printf '  --dry-run     (default) classify and report; NOTHING is removed and NO prune verb runs\n'
    printf '  --apply       remove aged orphaned BuildKit containers (+ volumes unless --no-volumes)\n'
    printf '  --volumes     (default) ARM the volume arms (named buildx state volumes + anonymous prune on >=23.0)\n'
    printf '  --no-volumes  DISARM them — the volume population is still counted and named\n'
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)    DRY_RUN=1; shift ;;
        --apply)      DRY_RUN=0; shift ;;
        --volumes)    VOLUMES=1; shift ;;
        --no-volumes) VOLUMES=0; shift ;;
        --help|-h)    usage ;;
        *) printf '%s: unknown argument: %s (see --help)\n' "$SCRIPT_NAME" "$1" >&2; exit 2 ;;
    esac
done

# ⛔ EVERY NUMERIC OPERAND BELOW REACHES AN ARITHMETIC COMPARISON. A non-numeric value makes `[ -ge ]`
# ERROR, and under `set -u` without `-e` the error status takes the `else` arm — which on a DELETER
# means "young enough, leave it" or, worse, "not greater, so it is old": the fail-open direction. And
# a value above intmax_t makes the comparison itself error, the same fail-open one size class up. So
# each is refused at startup, digit-checked AND magnitude-bounded.
_seam_ok() { # <name> <value>
    case "${2:-}" in
        ''|*[!0-9]*)
            printf '%s: FAIL-CLOSED — %s must be a whole number (got %s)\n' "$SCRIPT_NAME" "$1" "'${2:-}'" >&2
            return 1 ;;
    esac
    # ⛔ A LEADING ZERO IS REFUSED, not silently read as OCTAL: `08` in `$(( ))` is a syntax error and
    # in `[ -gt ]` is decimal — one value, two readings, decided by where it is used.
    case "$2" in
        0) : ;;
        0*) printf '%s: FAIL-CLOSED — %s=%s has a leading zero (octal in $(( )), decimal in [ ]); write it in decimal\n' \
                "$SCRIPT_NAME" "$1" "$2" >&2
            return 1 ;;
    esac
    local _n="${2#"${2%%[!0]*}"}"
    [ -n "$_n" ] || _n=0
    if [ "${#_n}" -gt 9 ]; then
        printf '%s: FAIL-CLOSED — %s=%s is out of range (at most 9 digits can be compared)\n' "$SCRIPT_NAME" "$1" "$2" >&2
        return 1
    fi
    return 0
}
_seam_ok REAP_DOCKER_BUILDX_MIN_AGE_SECONDS "$REAP_DOCKER_BUILDX_MIN_AGE_SECONDS" || exit 2
_seam_ok REAP_DOCKER_VOLUME_MIN_AGE_SECONDS "$REAP_DOCKER_VOLUME_MIN_AGE_SECONDS" || exit 2
_seam_ok REAP_DOCKER_IMAGE_MIN_AGE_HOURS "$REAP_DOCKER_IMAGE_MIN_AGE_HOURS" || exit 2
_seam_ok REAP_DOCKER_CACHE_MIN_AGE_HOURS "$REAP_DOCKER_CACHE_MIN_AGE_HOURS" || exit 2
_seam_ok REAP_DOCKER_CMD_TIMEOUT_SECONDS "$REAP_DOCKER_CMD_TIMEOUT_SECONDS" || exit 2
case "$DRY_RUN" in 0|1) ;; *) printf '%s: FAIL-CLOSED — REAP_DOCKER_DRY_RUN must be 0 or 1 (got %s)\n' "$SCRIPT_NAME" "'$DRY_RUN'" >&2; exit 2 ;; esac
case "$VOLUMES" in 0|1) ;; *) printf '%s: FAIL-CLOSED — REAP_DOCKER_VOLUMES must be 0 or 1 (got %s); an unreadable arming value must not arm a data-loss direction\n' "$SCRIPT_NAME" "'$VOLUMES'" >&2; exit 2 ;; esac
# ⛔ A ZERO AGE FLOOR IS REFUSED, NOT HONOURED. `0` makes `age >= 0` true for an entry created a
# microsecond ago, i.e. it turns the age gate into NO GATE — and a `0` rendered into a unit file is
# exactly how that arrives. The age gate is this file's primary proof that an entry is abandoned;
# without it, "orphaned" means only "nobody is touching it right now", which is true of a live build's
# builder in the gap between two calls.
for _z in "REAP_DOCKER_BUILDX_MIN_AGE_SECONDS:$REAP_DOCKER_BUILDX_MIN_AGE_SECONDS" \
          "REAP_DOCKER_VOLUME_MIN_AGE_SECONDS:$REAP_DOCKER_VOLUME_MIN_AGE_SECONDS" \
          "REAP_DOCKER_IMAGE_MIN_AGE_HOURS:$REAP_DOCKER_IMAGE_MIN_AGE_HOURS" \
          "REAP_DOCKER_CACHE_MIN_AGE_HOURS:$REAP_DOCKER_CACHE_MIN_AGE_HOURS"; do
    if [ "${_z#*:}" = 0 ]; then
        printf '%s: FAIL-CLOSED — %s=0 removes the AGE gate entirely (`age >= 0` holds for an entry created a moment ago); that is the one proof this class has that an entry is abandoned. Use at least 1.\n' \
            "$SCRIPT_NAME" "${_z%%:*}" >&2
        exit 2
    fi
done
if [ "$REAP_DOCKER_CMD_TIMEOUT_SECONDS" = 0 ]; then
    printf '%s: FAIL-CLOSED — REAP_DOCKER_CMD_TIMEOUT_SECONDS=0 makes `tb_timeout` run UNBOUNDED (`timeout 0` means no timeout), so one hung dockerd call would hold the pass forever\n' "$SCRIPT_NAME" >&2
    exit 2
fi

# ── output ──────────────────────────────────────────────────────────────────────────────────────
log_line() { printf '%s\n' "$*"; }

now_epoch() {
    if [ -n "$NOW_EPOCH_PIN" ]; then
        case "$NOW_EPOCH_PIN" in ''|*[!0-9]*) ;; *) printf '%s\n' "$NOW_EPOCH_PIN"; return 0 ;; esac
    fi
    date +%s 2>/dev/null || printf '0'
}

# ── RFC3339 parsing: FOUR mechanisms, because `docker inspect` is Go's RFC3339Nano ───────────────
# ⛔ THE FRACTION IS STRIPPED FIRST, WHOLE. `docker inspect -f '{{.Created}}'` emits ninE fractional
# digits (`2026-12-01T10:23:45.123456789Z`); BSD `date -f "%Y-%m-%dT%H:%M:%SZ"` cannot read it at all
# and `datetime.fromisoformat` before CPython 3.11 accepts EXACTLY 3 or 6 — and the macOS system
# python is 3.9. Sub-second precision cannot change an age measured in hours, so dropping it is
# lossless for this decision (the same reasoning, and the same four-rung order, as
# `lane-container-reap.sh:329` — a second parser would be a second answer).
_rd_gnu() { # <date-bin> <ts> — GNU: `date -u -d`
    local out
    out="$("$1" -u -d "$2" +%s 2>/dev/null)"
    case "${out:-}" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$out"
}
_rd_bsd() { # <date-bin> <ts> — BSD: `date -j -u -f <fmt>`
    local trimmed out
    trimmed="$(printf '%s' "$2" | sed -E 's/\.[0-9]+Z$/Z/; s/\.[0-9]+$//')"
    out="$("$1" -ju -f "%Y-%m-%dT%H:%M:%SZ" "$trimmed" +%s 2>/dev/null)"
    case "${out:-}" in ''|*[!0-9]*) : ;; *) printf '%s\n' "$out"; return 0 ;; esac
    out="$("$1" -ju -f "%Y-%m-%d %H:%M:%S" "$trimmed" +%s 2>/dev/null)"
    case "${out:-}" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$out"
}
_rd_py() { # <ts> — python3, the last rung
    command -v python3 >/dev/null 2>&1 || return 1
    local out
    out="$(python3 -c 'import re,sys,datetime
s=sys.argv[1].strip()
s=re.sub(r"\.[0-9]+","",s)
if s.endswith("Z"): s=s[:-1]+"+00:00"
try:
    dt=datetime.datetime.fromisoformat(s)
except Exception:
    sys.exit(1)
if dt.tzinfo is None: dt=dt.replace(tzinfo=datetime.timezone.utc)
print(int(dt.timestamp()))' "$1" 2>/dev/null)"
    case "${out:-}" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$out"
}
# parse_rfc3339_epoch <ts> — integer epoch, rc 1 when NO mechanism could read it.
parse_rfc3339_epoch() {
    local ts="${1:-}"
    [ -n "$ts" ] || return 1
    _rd_gnu date "$ts" && return 0
    if command -v gdate >/dev/null 2>&1; then _rd_gnu gdate "$ts" && return 0; fi
    _rd_bsd date "$ts" && return 0
    _rd_py "$ts" && return 0
    return 1
}

# created_epoch <ts> — the AGE proof, with the ZERO/SENTINEL guard that the whole class turns on.
# ⛔ FOUR WAYS A TIMESTAMP LOOKS OLD AND IS NOT: empty (Go prints nothing for a nil field), the
# `0001-01-01T00:00:00Z` zero value, an unparseable string, and a pre-2000 epoch (a broken clock, or
# `date` reading a bare number as a date). Every one of them returns non-zero, i.e. the caller counts
# `unmeasurable` and KEEPS the entry. Turning any of them into `0` would make the entry maximally
# aged — a fail-OPEN age gate, which on this class deletes a live builder.
created_epoch() {
    local ts="${1:-}" e
    [ -n "$ts" ] || return 1
    case "$ts" in 0001-01-01*) return 1 ;; esac
    e="$(parse_rfc3339_epoch "$ts")" || return 1
    case "$e" in ''|*[!0-9]*) return 1 ;; esac
    # 2000-01-01T00:00:00Z. Nothing on this estate predates it, and a value below it is a parse
    # artefact rather than a fact.
    [ "$e" -ge 946684800 ] || return 1
    printf '%s\n' "$e"
}

# ── the data root (needed only to tell "the daemon is down" from "the daemon is down and the bytes
#    are still here" — the #2605/#2606 false-PASS shape one layer down) ────────────────────────────
resolve_root_dir() {
    local dj r
    if [ "$ROOT_DIR_SET" = 1 ] && [ -n "$ROOT_DIR_SEAM" ]; then
        printf '%s\n' "$ROOT_DIR_SEAM"
        return 0
    fi
    dj="/etc/docker/daemon.json"
    if [ -r "$dj" ]; then
        # A one-token read, not a JSON parser: the file is flat and the key is unique. `data-root` is
        # docker's own spelling; no second key means "use the built-in default", which is the answer
        # below anyway.
        r="$(tr ',' '\n' <"$dj" 2>/dev/null | sed -n 's/.*"data-root"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
        if [ -n "$r" ]; then printf '%s\n' "$r"; return 0; fi
    fi
    printf '/var/lib/docker\n'
}

# ── the process census: FAIL-CLOSED, ONE fresh read per question ────────────────────────────────
# ⛔ REDIRECTED TO A FILE, NEVER PIPED INTO A QUIET `grep`. Under `pipefail` a `grep -q` that exits on
# its first match SIGPIPEs the producer and the PIPELINE status becomes non-zero, so a fail-closed
# "is a build live?" gate reports a FALSE NEGATIVE (agent-infra#841) — on this class that is a live
# builder deleted. The census is captured once into `$PS_TABLE`; every question reads that FILE.
PS_TABLE=""
PS_READ=0
ps_read() { # -> 0 census captured, 1 unreadable (the caller must FAIL CLOSED)
    local out rc
    out="$(tb_timeout "$REAP_DOCKER_CMD_TIMEOUT_SECONDS" "$PS_BIN" -axo pid=,command= 2>/dev/null)"; rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
        PS_TABLE=""; PS_READ=0; return 1
    fi
    printf '%s\n' "$out" >"$PS_FILE" 2>/dev/null || { PS_TABLE=""; PS_READ=0; return 1; }
    PS_TABLE="$PS_FILE"; PS_READ=1
    return 0
}
# ps_probe_unreadable <why> — the single fail-closed exit every caller uses, so the census can only be
# "unreadable" one way and every surface names it.
ps_probe_unreadable() {
    CENSUS="unreadable"
    UNMEASURABLE=$((UNMEASURABLE + 1))
    log_line "reap-docker: ⛔ CENSUS UNREADABLE — '$PS_BIN -axo pid=,command=' did not answer ($1), so no candidate's liveness can be proved. NOTHING will be removed and this pass FAILS CLOSED (an orphaned-looking builder may belong to a live build)."
}
# ps_holds <needle> — is this token anywhere in the FRESH census? Reads the file, no pipe.
ps_holds() {
    [ -n "$1" ] || return 1
    [ -n "$PS_TABLE" ] || return 1
    grep -F -q -- "$1" "$PS_TABLE" 2>/dev/null
}

# ── name classification ────────────────────────────────────────────────────────────────────────
# The shared instances that must never be removed (`lane-container-reap.sh:171` PROTECTED, the
# tortoise tools' PROTECTED_NAMES) and the whole population `lane-container-reap.sh` (#3372) owns.
# ⛔ THIS IS DEFENCE IN DEPTH, NOT THE ONLY GATE: the prefix patterns below (`^buildx_buildkit_...`)
# already exclude every one of these names. It exists because "the prefix is the gate" is exactly the
# reasoning that fails when somebody widens the prefix to `^buildx_` — and then a name in THIS list is
# the only thing between a shared FalkorDB's volume and `docker volume rm`.
is_protected_name() { # <name>
    local n="${1:-}"
    case "$n" in
        '' ) return 0 ;;
        falkordb|falkordb-16379|fdb-6599|w6213-fdb) return 0 ;;
        falkordb-[0-9]*) return 0 ;;
        fdb-lane-*) return 0 ;;
        *-pg|*-fdb) return 0 ;;
        tortoise-ci-*) return 0 ;;
    esac
    return 1
}
# is_buildx_container <name> — Arm 1's ONLY entry predicate.
is_buildx_container() {
    case "${1:-}" in buildx_buildkit_builder-*) return 0 ;; esac
    return 1
}
# is_buildx_state_volume <name> — Arm 2's ONLY entry predicate.
is_buildx_state_volume() {
    case "${1:-}" in
        buildx_buildkit_*_state) case "${1}" in *[[:space:]]*) return 1 ;; esac; return 0 ;;
    esac
    return 1
}
# is_anonymous_volume <name> — what Docker 23+ `volume prune` removes by default: an anonymous volume
# carries the daemon's generated 64-hex name. Used ONLY to decide whether a dry run has something to
# report (the apply path lets the DAEMON choose, which is the authoritative set).
is_anonymous_volume() {
    case "${1:-}" in
        *[!0-9a-f]*) return 1 ;;
    esac
    [ "${#1}" -eq 64 ] || return 1
    return 0
}
# builder_tokens <container-name> — the THREE spellings a live build can leave in `ps`: the container
# name (`buildx_buildkit_builder-<uuid>0`), the builder name (`builder-<uuid>`, minus the trailing
# node index) and the bare UUID. One per line; empty when the name is not the expected shape.
builder_tokens() {
    local n="${1:-}" rest builder uuid
    case "$n" in buildx_buildkit_*) rest="${n#buildx_buildkit_}" ;; *) return 0 ;; esac
    printf '%s\n' "$n"
    printf '%s\n' "$rest"
    builder="${rest%0}"
    [ -n "$builder" ] && printf '%s\n' "$builder"
    # `builder-<uuid>` -> `<uuid>`; the UUID is what `docker buildx` puts in its own argv.
    case "$builder" in
        *-*) uuid="${builder##*-}"; [ -n "$uuid" ] && printf '%s\n' "$uuid" ;;
    esac
    return 0
}
# ps_holds_any <tokens-newline-separated> — 0 when ANY token appears in the census.
ps_holds_any() {
    local t
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        ps_holds "$t" && return 0
    done <<<"$1"
    return 1
}

# ── the reclaimed-figure parser ────────────────────────────────────────────────────────────────
# `docker image prune` prints `Total reclaimed space: 1.2GB`; BuildKit's `docker builder prune` prints
# a TOP table ending with `Total:\t1.45GB` (a real TAB, which is why the match is on `^Total:` and the
# value is trimmed rather than split on spaces). `Deleted Images:` appears only when something went.
# `0B`, `0.0B`, `0 B` and `0` are ZERO — a pass that reclaimed nothing must not claim a `df` delta.
_size_nonzero() { # <token like 1.45GB | 0B | 512kB | 12.3MB> -> 0 (zero) | 1 (non-zero)
    local s="${1:-}"
    # strip whitespace (Docker prints `0B`, `0 B`, `Total:\t0B`)
    s="$(printf '%s' "$s" | tr -d '[:space:]')"
    [ -n "$s" ] || { printf '0\n'; return 0; }
    case "$s" in
        *[!0-9.BkKMGTPi]*) printf '1\n'; return 0 ;;   # an unrecognised figure is NOT a zero
    esac
    # strip the unit suffix, then ask whether any digit is non-zero
    s="$(printf '%s' "$s" | sed -E 's/^([0-9]+(\.[0-9]+)?).*/\1/')"
    case "$s" in
        ''|*[!0-9.]*) printf '1\n'; return 0 ;;
    esac
    case "$(printf '%s' "$s" | tr -d '0.')" in
        '') printf '0\n' ;;
        *)  printf '1\n' ;;
    esac
}
# reclaimed_any <log-text> — 1 when docker's own report carries a non-zero figure.
reclaimed_any() {
    local text="$1" line val total
    total=0
    while IFS= read -r line; do
        case "$line" in
            'Total reclaimed space:'*)
                val="${line#Total reclaimed space:}"
                [ "$(_size_nonzero "$val")" = 1 ] && total=1
                ;;
            Total:*)
                val="${line#Total:}"
                [ "$(_size_nonzero "$val")" = 1 ] && total=1
                ;;
            'Deleted Images:'*|'Deleted build cache objects:'*)
                total=1
                ;;
        esac
    done <<<"$text"
    printf '%s\n' "$total"
}

# ── docker invocation ─────────────────────────────────────────────────────────────────────────
# ONE bounded wrapper, so no probe is unbounded and no test needs to stub a second path.
dk() { tb_timeout "$REAP_DOCKER_CMD_TIMEOUT_SECONDS" "$DOCKER_BIN" "$@"; }

# ── STATE ─────────────────────────────────────────────────────────────────────────────────────
CENSUS="ok"
CANDIDATES=0
REAPED=0
KEPT=0
UNMEASURABLE=0
FAILED=0
RECLAIMED_ANY=0
SERVER_MAJOR=""
ROOT_DIR=""
PASS_RC=0
PS_FILE=""
PS_TABLE=""
PS_READ=0

if tb_bound_tmp; then
    # ⛔ A FULL `/` MUST NOT FAIL THE CLASS CLOSED ON ITS OWN SCRATCH. Measured 2026-12-19 on pi-cell-4
    # (0 bytes free on `/`): TMPDIR=/tmp was unusable, the census file could not be written, and the
    # docker class failed closed on the one pass it was needed. bounded.sh falls back to a tmpfs
    # candidate; disclose it on the class output so a full-disk pass is never silent.
    if [ "${TB_BOUND_TMP_FALLBACK:-0}" = 1 ]; then
        log_line "reap-docker: ⚠ scratch fallback — ${TMPDIR:-/tmp} is unusable; the process census and bounded probes use $TB_BOUND_TMP"
    fi
else
    printf '%s: warn: no writable TMPDIR and no writable fallback — the process census will use a fallback path\n' "$SCRIPT_NAME" >&2
fi
BOUND_TMP="${TB_BOUND_TMP:-${TMPDIR:-/tmp}}"
PS_FILE="$BOUND_TMP/reap-docker-ps.$$"
cleanup() {
    rm -f "$PS_FILE" 2>/dev/null
    command -v tb_bound_cleanup >/dev/null 2>&1 && tb_bound_cleanup
    return 0
}
trap cleanup EXIT

# ── 1. the binary, the daemon, and the data root ───────────────────────────────────────────────
ROOT_DIR="$(resolve_root_dir)"

if ! command -v "$DOCKER_BIN" >/dev/null 2>&1; then
    CENSUS="absent"
    log_line "reap-docker: no '$DOCKER_BIN' on PATH — nothing on this box holds Docker bytes (census=absent, this is a MEASUREMENT, not a failed read)"
    log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=0 reaped=0 kept=0 unmeasurable=0 failed=0 reclaimed_any=0 root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"
    exit 0
fi

_iout=""
_irc=0
_iout="$(dk info 2>&1 >/dev/null)"; _irc=$?

if [ "$_irc" -ne 0 ]; then
    case "$_iout" in
        *"permission denied"*|*"not permitted"*|*"operation not permitted"*)
            # ⛔ A DENIED SOCKET IS NOT AN ABSENT DAEMON. The reclaimable bytes are THERE and this user
            # cannot touch them: reporting "no daemon" would paint a green row over the exact state the
            # issue measured.
            CENSUS="unreadable"
            log_line "reap-docker: ⛔ the docker daemon is UNREACHABLE from this user (permission) — reclaimable images/volumes exist and this pass cannot prune them. FAIL-CLOSED."
            log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=0 reaped=0 kept=0 unmeasurable=1 failed=0 reclaimed_any=0 root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"
            exit 3 ;;
        *"Cannot connect to the Docker daemon"*|*"Is the docker daemon running"*|*"dial unix"*|*"dial tcp"*)
            if [ -d "$ROOT_DIR" ]; then
                # ⛔ #2605/#2606, ONE LAYER DOWN. The daemon is down but its data root EXISTS, so the
                # images and volumes are still on this filesystem — and a class that reported
                # `candidates=0` here would read "nothing to reclaim" on the box whose images fill the
                # disk. FAIL-CLOSED.
                CENSUS="daemon-stopped-bytes-present"
                log_line "reap-docker: ⛔ the docker daemon is STOPPED but its data root ${ROOT_DIR} EXISTS — the bytes are on this filesystem and this pass cannot measure or reclaim them. FAIL-CLOSED (that is not 'nothing to reclaim')."
                log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=0 reaped=0 kept=0 unmeasurable=1 failed=0 reclaimed_any=0 root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"
                exit 3
            fi
            CENSUS="daemon-stopped"
            log_line "reap-docker: the docker daemon is not running and ${ROOT_DIR} does not exist — this box holds no Docker bytes (a true, clean 'nothing to reclaim'; the ordinary macOS-with-Desktop-closed shape)"
            log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=0 reaped=0 kept=0 unmeasurable=0 failed=0 reclaimed_any=0 root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"
            exit 0 ;;
        *)
            CENSUS="unreadable"
            log_line "reap-docker: ⛔ CANNOT-VERIFY — 'docker info' failed ($(printf '%s' "$_iout" | head -1)); whether a prune is possible cannot be established. FAIL-CLOSED."
            log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=0 reaped=0 kept=0 unmeasurable=1 failed=0 reclaimed_any=0 root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"
            exit 3 ;;
    esac
fi

# The daemon's OWN idea of where its bytes live, when it will say: a relocated data root makes the
# `/var/lib/docker` stat meaningless, and `disk-reaper.sh` measures `df` against `root_dir=`.
_droot="$(dk info --format '{{.DockerRootDir}}' 2>/dev/null | head -1)"
case "${_droot:-}" in
    /*) ROOT_DIR="$_droot" ;;
esac

log_line "reap-docker: daemon reachable; data root=${ROOT_DIR} buildx_min_age=${REAP_DOCKER_BUILDX_MIN_AGE_SECONDS}s volume_min_age=${REAP_DOCKER_VOLUME_MIN_AGE_SECONDS}s image_hours=${REAP_DOCKER_IMAGE_MIN_AGE_HOURS}h cache_hours=${REAP_DOCKER_CACHE_MIN_AGE_HOURS}h volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"

# ── 2. the process census (one read; re-read before every removal) ─────────────────────────────
if ! ps_read; then
    ps_probe_unreadable "the probe returned non-zero or nothing"
    log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=0 reaped=0 kept=0 unmeasurable=${UNMEASURABLE} failed=0 reclaimed_any=0 root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed)"
    exit 3
fi

is_dry() { [ "$DRY_RUN" = "1" ]; }

NOW="$(now_epoch)"
log_line "reap-docker: now=${NOW}"

# reap_one_container <id> <name> — Age + liveness already satisfied; REMOVE, with a fresh re-probe.
# ⛔ THE RE-PROBE IS A FRESH PROCESS TABLE, not a second look at the frozen one: classification can be
# seconds old, and a `docker buildx build` that STARTED inside that window must not lose its builder.
# A re-probe that cannot answer KEEPS the candidate (fail-closed), because "I could not ask" is not
# "nobody is using it".
reap_one_container() {
    local id="$1" name="$2" tokens
    tokens="$(builder_tokens "$name")"
    if ! ps_read; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        KEPT=$((KEPT + 1))
        log_line "reap-docker: KEPT   ${name} reason=toctou:ps-unreadable (the census could not be re-read immediately before the removal)"
        return 0
    fi
    if ps_holds_any "$tokens"; then
        KEPT=$((KEPT + 1))
        log_line "reap-docker: KEPT   ${name} reason=toctou:live-process (a build started between classification and removal)"
        return 0
    fi
    if is_dry; then
        log_line "reap-docker: WOULD-REMOVE ${name} age>=${REAP_DOCKER_BUILDX_MIN_AGE_SECONDS}s (orphaned BuildKit builder; no live buildx/build references it)"
        return 0
    fi
    if dk rm -f "$id" >/dev/null 2>&1; then
        REAPED=$((REAPED + 1))
        log_line "reap-docker: REAPED ${name} kind=buildx-container"
    else
        FAILED=$((FAILED + 1))
        log_line "reap-docker: ERR    ${name} reason=remove-failed (docker rm -f returned non-zero)"
    fi
    return 0
}

# ── ARM 1: orphaned `buildx_buildkit_builder-*` CONTAINERS ─────────────────────────────────────
# ⛔ `docker ps -a --format '{{.ID}}\t{{.Names}}'` AND NOT `{{.CreatedAt}}`: the latter prints Go's
# `time.Time.String()` (`2026-12-01 10:23:45 +0000 UTC`), NOT RFC3339 — feeding it to the parser is
# how an age gate silently becomes `unmeasurable` for EVERY container, which reads as "nothing to do"
# forever. The timestamp comes from `docker inspect -f '{{.Created}}'`, the same read
# `lane-container-reap.sh:689` uses.
arm1_containers() {
    local listing id name ts epoch age reason
    listing="$(dk ps -a --format '{{.ID}}	{{.Names}}' 2>/dev/null)"
    if [ -z "$listing" ]; then
        # An EMPTY list and a FAILED list are the same string here, so ask again with the status.
        if ! dk ps -a --format '{{.ID}}' >/dev/null 2>&1; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "reap-docker: ⚠️  ARM1 containers NOT measured — 'docker ps -a' did not answer; the image/container population is UNKNOWN, not empty"
            return 0
        fi
    fi
    while IFS='	' read -r id name; do
        [ -n "$name" ] || continue
        if is_protected_name "$name"; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   ${name} reason=protected (shared instance / lane-container-reap population)"
            continue
        fi
        if ! is_buildx_container "$name"; then
            # Out of this class's scope BY DESIGN — not a candidate, not a keep, not a count. Naming it
            # would make an ordinary box's image/container population look like a decision this class
            # took.
            continue
        fi
        ts="$(dk inspect --format '{{.Created}}' "$id" 2>/dev/null | head -1)"
        epoch="$(created_epoch "$ts")" || epoch=""
        if [ -z "$epoch" ]; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   ${name} reason=unmeasurable-created (docker reported '${ts:-<empty>}' — a zero/sentinel/unparseable creation time is NOT proof of age)"
            continue
        fi
        age=$((NOW - epoch))
        if [ "$age" -lt "$REAP_DOCKER_BUILDX_MIN_AGE_SECONDS" ]; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   ${name} reason=too-young age=${age}s floor=${REAP_DOCKER_BUILDX_MIN_AGE_SECONDS}s"
            continue
        fi
        if ps_holds_any "$(builder_tokens "$name")"; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   ${name} reason=live-process (a process table entry names this builder — a build is using it)"
            continue
        fi
        CANDIDATES=$((CANDIDATES + 1))
        reap_one_container "$id" "$name"
    done <<<"$listing"
    return 0
}

# ── ARM 2: `LINKS=0` named `buildx_buildkit_*_state` VOLUMES (default ON, `--no-volumes` disarms) ─
# ⛔ THE MEASURED 27.4 GB. These are NAMED volumes, so Docker 23+'s anonymous-only `volume prune -f`
# reclaims 0 B of them (measured: `Total reclaimed space: 0B` on exactly this population). They are
# removed INDIVIDUALLY by name — never by a global `--all` — and only when dangling (`LINKS=0`
# expressed as `--filter dangling=true`, which is the same set the daemon reports) and aged past the
# volume floor.
#
# ⛔ ARM 2 AND ARM 3 SHARE ONE ENUMERATION. Two `docker volume ls` calls in one pass is two answers to
# one question, and the population is the same set.
ARM2_VOLUMES_LISTING=""
arm2_volumes() {
    local listing name ts epoch age
    listing="$ARM2_VOLUMES_LISTING"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if is_protected_name "$name"; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   volume:${name} reason=protected"
            continue
        fi
        if ! is_buildx_state_volume "$name"; then
            # A dangling NAMED volume that is not BuildKit's own state — `falkordb_data`,
            # `postgres_data`, an operator's named volume. ⛔ THIS CLASS NEVER TOUCHES THOSE: a named
            # volume with no holder is a STOPPED SERVICE's data, and #907 is the recorded instance of
            # losing exactly that (#1678's deletion-tool rule). Named for the operator, never reaped.
            log_line "reap-docker: OUT-OF-SCOPE volume:${name} reason=not-buildx-state (a dangling NAMED volume is a stopped service's data — this class never removes one)"
            continue
        fi
        ts="$(dk volume inspect --format '{{.CreatedAt}}' "$name" 2>/dev/null | head -1)"
        epoch="$(created_epoch "$ts")" || epoch=""
        if [ -z "$epoch" ]; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   volume:${name} reason=unmeasurable-created ('${ts:-<empty>}' — a zero/sentinel creation time is NOT proof of age)"
            continue
        fi
        age=$((NOW - epoch))
        if [ "$age" -lt "$REAP_DOCKER_VOLUME_MIN_AGE_SECONDS" ]; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   volume:${name} reason=too-young age=${age}s floor=${REAP_DOCKER_VOLUME_MIN_AGE_SECONDS}s"
            continue
        fi
        CANDIDATES=$((CANDIDATES + 1))
        if [ "$VOLUMES" != 1 ]; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   volume:${name} reason=volumes-disarmed (REAP_DOCKER_VOLUMES=0 / --no-volumes; a volume removal is explicitly disarmed)"
            continue
        fi
        if is_dry; then
            log_line "reap-docker: WOULD-REMOVE volume:${name} age>=${REAP_DOCKER_VOLUME_MIN_AGE_SECONDS}s (orphaned BuildKit builder state, LINKS=0)"
            continue
        fi
        if dk volume rm "$name" >/dev/null 2>&1; then
            REAPED=$((REAPED + 1))
            log_line "reap-docker: REAPED volume:${name} kind=buildx-state-volume"
        else
            FAILED=$((FAILED + 1))
            log_line "reap-docker: ERR    volume:${name} reason=remove-failed (docker volume rm returned non-zero)"
        fi
    done <<<"$listing"
    return 0
}

# ── ARM 3: the daemon's own ANONYMOUS-ONLY `volume prune` (Docker >= 23.0) ────────────────────
# ⛔ THE VERSION GATE IS THE DATA-LOSS GATE. `docker volume prune` has removed ANONYMOUS unused
# volumes ONLY since 23.0 — `--all` exists precisely because the default set changed there. On an
# older daemon the same command takes every UNUSED volume, NAMED ones included: the durable volume
# `docker compose down` deliberately preserves. An UNREADABLE version is therefore a SKIP with a
# named reason (`census=partial`), never "assume modern".
# arm3_report_dry <server-version> — the READ-ONLY half of arm 3: count the dangling anonymous volumes
# and say what an armed pass would do. It runs no prune verb and cannot.
arm3_report_dry() {
    local srv="$1" n_anon=0 name
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        is_anonymous_volume "$name" && n_anon=$((n_anon + 1))
    done <<<"$ARM2_VOLUMES_LISTING"
    if [ "$n_anon" -gt 0 ]; then
        CANDIDATES=$((CANDIDATES + 1))
        log_line "reap-docker: WOULD-PRUNE kind=anon-volumes count=${n_anon} (server ${srv} >= 23.0 prunes ANONYMOUS unused volumes only)"
    else
        log_line "reap-docker: nothing to prune kind=anon-volumes (no dangling anonymous volume)"
    fi
    return 0
}

arm3_anonymous_prune() {
    local srv log n_anon=0 name _prc=0
    srv="$(dk version --format '{{.Server.Version}}' 2>/dev/null | head -1)"
    SERVER_MAJOR="${srv%%.*}"
    case "$SERVER_MAJOR" in
        ''|*[!0-9]*)
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "reap-docker: ⚠️  ARM3 anonymous volume prune SKIPPED — server version unreadable ('${srv:-none}'), so the verb's blast radius cannot be established (pre-23 removes NAMED volumes too)"
            return 0 ;;
    esac
    if [ "$SERVER_MAJOR" -lt 23 ]; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "reap-docker: ⚠️  ARM3 anonymous volume prune SKIPPED — server ${srv} < 23.0 prunes NAMED unused volumes too; not a verb this class may run"
        return 0
    fi
    if [ "$VOLUMES" != 1 ]; then
        # COUNTED, NOT SILENT: an operator who has not armed volumes still needs to see the size of
        # the opportunity, or "docker is fine" and "docker is not armed" read identically.
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            is_anonymous_volume "$name" && n_anon=$((n_anon + 1))
        done <<<"$ARM2_VOLUMES_LISTING"
        if [ "$n_anon" -gt 0 ]; then
            CANDIDATES=$((CANDIDATES + n_anon))
            KEPT=$((KEPT + n_anon))
        fi
        log_line "reap-docker: KEPT   kind=anon-volumes count=${n_anon} reason=volumes-disarmed (REAP_DOCKER_VOLUMES=0 / --no-volumes)"
        return 0
    fi
    # ⛔ THIS LINE IS THE SAFETY PROPERTY, AND IT IS ONE ANCHORABLE LINE ON PURPOSE. The prune below is
    # UNREACHABLE in a dry run, so no amount of argument handling can make a dry run reclaim a byte —
    # and `scripts/reap-docker.test.sh` mutates exactly this line to prove the dry run really stops here
    # (with the arm merely `return`-ing from inside the branch, a mutation could not tell "the dry run
    # returned" from "the dry run fell through").
    if is_dry; then arm3_report_dry "$srv"; return 0; fi
    log="$(dk volume prune -f 2>&1)"; _prc=$?
    if [ "$_prc" -ne 0 ]; then
        FAILED=$((FAILED + 1))
        log_line "reap-docker: ERR    kind=anon-volumes reason=prune-failed rc=${_prc} ($(printf '%s' "$log" | head -1))"
        return 0
    fi
    if [ "$(reclaimed_any "$log")" = 1 ]; then
        RECLAIMED_ANY=1
        CANDIDATES=$((CANDIDATES + 1))
        log_line "reap-docker: REAPED kind=anon-volumes (docker reported a non-zero reclaim)"
    else
        log_line "reap-docker: nothing to prune kind=anon-volumes (docker reported 0B)"
    fi
    return 0
}

# _image_in_use <img-id> <refs-nl> <used-ids-nl> <used-refs-nl> — 0 when any container references
# the image by ID (full or sha256-stripped) or by one of its repo:tag refs.
_image_in_use() {
    local img_id="$1" refs="$2" used_ids="$3" used_refs="$4" ref bare_id
    bare_id="${img_id#sha256:}"
    if [ -n "$used_ids" ]; then
        if grep -Fxq -- "$img_id" <<<"$used_ids"; then return 0; fi
        if [ -n "$bare_id" ] && grep -Fxq -- "$bare_id" <<<"$used_ids"; then return 0; fi
    fi
    if [ -n "$used_refs" ]; then
        if grep -Fxq -- "$img_id" <<<"$used_refs"; then return 0; fi
        if [ -n "$bare_id" ] && grep -Fxq -- "$bare_id" <<<"$used_refs"; then return 0; fi
        while IFS= read -r ref; do
            [ -n "$ref" ] || continue
            if grep -Fxq -- "$ref" <<<"$used_refs"; then return 0; fi
        done <<<"$refs"
    fi
    return 1
}

# Docker flushes successful rows even on exit 1, then reports each missing object.
# Account for each requested ID once, without multiplying the timeout by the fleet size.
_arm4_container_images() {
    local rows rc=0
    # Generic inspect can turn "not supported" into "no such object".
    rows="$(dk inspect --type=container --format '{{.ID}} {{.Image}}' "$@" 2>&1)" || rc=$?
    [ "$rc" -le 1 ] || return 1
    awk -v rc="$rc" '
        BEGIN {
            for (i = 1; i < ARGC; i++) pending[ARGV[i]] = 1
            remaining = ARGC - 1
            ARGC = 1
        }
        /^$/ { next } # Docker prints a blank line when all objects disappeared.
        {
            id = $NF
            if (NF == 2 && $2 ~ /^sha256:[0-9a-f]+$/ && length($2) == 71) {
                id = $1
                print "ok " $1 " " $2
            } else if ($0 == "Error: No such object: " id ||
                       $0 == "error: no such object: " id ||
                       $0 == "Error response from daemon: No such container: " id) {
                print "missing " id
                missing = 1
            } else exit 1
            if (!(id in pending)) exit 1
            delete pending[id]
            remaining--
        }
        END { if (remaining != 0 || rc != missing + 0) exit 1 }
    ' "$@" <<<"$rows"
}

# arm4_reap_aged_unused_images <dry|apply> — Docker 29 (io.containerd.snapshotter.v1) returns 0B from
# `docker image prune -af --filter label!=ci.persist=true` whenever Config.Labels is null (which is true
# for CI smoke and base images). This enumerates images explicitly, excludes every image referenced by
# any container (fail-closed if `docker ps -a` fails), honors `ci.persist=true`, enforces the RFC3339
# age floor (fail-closed on zero/sentinel/unparseable Created), re-probes the process table before
# removal, and invokes `docker image rm` without `-f`.
arm4_reap_aged_unused_images() {
    local mode="$1" img_listing _irc=0 used_cids _pcrc=0 used_img_refs _prrc=0 used_img_ids=""
    local _cid _cid_arr=() seen_ids="" img_id repo_tag refs ref meta ts persist epoch age min_age_s
    local inspected row _ok_rest inspected_ids=() missing_ids=() recheck_rc recheck_error=""
    local disp_ref rm_out _rmrc=0 img_removed=0
    img_listing="$(dk images --no-trunc --format '{{.ID}}	{{.Repository}}:{{.Tag}}' 2>/dev/null)"; _irc=$?
    if [ "$_irc" -ne 0 ]; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "reap-docker: ⚠️  ARM4 explicit image scan NOT measured — 'docker images' failed (rc=${_irc})"
        return 0
    fi
    [ -n "$img_listing" ] || return 0

    # Validate before command substitution strips blank rows. A prefix cannot
    # match the full ID in the missing-container recheck.
    used_cids="$(dk ps -a --no-trunc --format '{{.ID}}' 2>/dev/null | LC_ALL=C awk '
        length($0) != 64 || /[^0-9a-f]/ || seen[$0]++ { invalid = 1 }
        { print }
        END { if (invalid) exit 1 }
    ')"; _pcrc=$?
    if [ "$_pcrc" -ne 0 ]; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "reap-docker: ⚠️  ARM4 explicit image scan SKIPPED — 'docker ps -a' IDs unreadable, malformed or duplicate (rc=${_pcrc}); refusing to delete images"
        return 0
    fi
    used_img_refs="$(dk ps -a --no-trunc --format '{{.Image}}' 2>/dev/null)"; _prrc=$?
    if [ "$_prrc" -ne 0 ]; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "reap-docker: ⚠️  ARM4 explicit image scan SKIPPED — 'docker ps -a' images unreadable (rc=${_prrc}); refusing to delete images"
        return 0
    fi
    while IFS= read -r _cid; do
        [ -n "$_cid" ] && _cid_arr+=("$_cid")
    done <<<"$used_cids"
    if [ "${#_cid_arr[@]}" -gt 0 ]; then
        inspected="$(_arm4_container_images "${_cid_arr[@]}")" || {
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "reap-docker: ⚠️  ARM4 explicit image scan SKIPPED — 'docker inspect' on containers failed; refusing to delete images"
            return 0
        }
        while IFS= read -r row; do
            case "$row" in
                "missing "*) missing_ids+=("${row#missing }") ;;
                "ok "*)
                    _ok_rest="${row#ok }"
                    inspected_ids+=("${_ok_rest%% *}")
                    used_img_ids="$used_img_ids${_ok_rest#* }"$'\n' ;;
            esac
        done <<<"$inspected"
    fi

    # A daemon error can look like a missing container. Every remaining ID must
    # have been inspected: even non-forced removal can untag a replacement's image.
    # Stream rows so a blank line cannot become an empty listing.
    if [ "${#missing_ids[@]}" -gt 0 ]; then
        dk ps -a --no-trunc --format '{{.ID}}' 2>/dev/null | LC_ALL=C awk '
            BEGIN {
                for (i = 1; i < ARGC && ARGV[i] != "SEP"; i++) missing[ARGV[i]] = 1
                for (i++; i < ARGC; i++) inspected[ARGV[i]] = 1
                ARGC = 1
            }
            length($0) != 64 || /[^0-9a-f]/ || seen[$0]++ { invalid = 1; next }
            $0 in missing { listed = 1 }
            !($0 in inspected) { uninspected = 1 }
            END {
                if (listed) exit 42
                if (invalid) exit 1
                if (uninspected) exit 43
            }
        ' "${missing_ids[@]}" SEP ${inspected_ids[@]+"${inspected_ids[@]}"}
        recheck_rc=("${PIPESTATUS[@]}")
        if [ "${recheck_rc[0]}" -ne 0 ]; then
            recheck_error="failed (rc=${recheck_rc[0]})"
        elif [ "${recheck_rc[1]}" -eq 42 ]; then
            recheck_error="still lists a container reported missing by inspect"
        elif [ "${recheck_rc[1]}" -eq 43 ]; then
            recheck_error="lists a newly observed container absent from the inspected census"
        elif [ "${recheck_rc[1]}" -ne 0 ]; then
            recheck_error="returned malformed or unreadable container IDs"
        fi
        if [ -n "$recheck_error" ]; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            log_line "reap-docker: ⚠️  ARM4 explicit image scan SKIPPED — 'docker ps -a' recheck ${recheck_error}; refusing to delete images"
            return 0
        fi
    fi

    min_age_s=$((REAP_DOCKER_IMAGE_MIN_AGE_HOURS * 3600))
    # Collect unique image IDs (bash 3.2 compatible; no associative arrays).
    while IFS='	' read -r img_id repo_tag; do
        [ -n "$img_id" ] || continue
        if [ -z "$seen_ids" ] || ! grep -Fxq -- "$img_id" <<<"$seen_ids"; then
            seen_ids="${seen_ids}${img_id}"$'\n'
        fi
    done <<<"$img_listing"

    while IFS= read -r img_id; do
        [ -n "$img_id" ] || continue
        refs=""
        while IFS='	' read -r _id repo_tag; do
            [ "$_id" = "$img_id" ] || continue
            [ -n "$repo_tag" ] || continue
            case "$repo_tag" in
                '<none>:<none>'|*':<none>'|'<none>:'*) continue ;;
            esac
            if [ -z "$refs" ] || ! grep -Fxq -- "$repo_tag" <<<"$refs"; then
                refs="${refs}${repo_tag}"$'\n'
            fi
        done <<<"$img_listing"

        if _image_in_use "$img_id" "$refs" "$used_img_ids" "$used_img_refs"; then
            continue
        fi

        meta="$(dk inspect --format '{{.Created}}	{{if and .Config .Config.Labels}}{{index .Config.Labels "ci.persist"}}{{end}}' "$img_id" 2>/dev/null | head -1)"
        IFS='	' read -r ts persist <<<"$meta"
        if [ "$persist" = "true" ]; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   image:${img_id} reason=ci.persist"
            continue
        fi

        epoch="$(created_epoch "$ts")" || epoch=""
        if [ -z "$epoch" ]; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   image:${img_id} reason=unmeasurable-created (docker reported '${ts:-<empty>}' — a zero/sentinel/unparseable creation time is NOT proof of age)"
            continue
        fi

        age=$((NOW - epoch))
        if [ "$age" -lt "$min_age_s" ]; then
            continue
        fi

        disp_ref="${refs%%$'\n'*}"
        [ -n "$disp_ref" ] || disp_ref="$img_id"
        if [ "$mode" = "dry" ]; then
            CANDIDATES=$((CANDIDATES + 1))
            log_line "reap-docker: WOULD-REMOVE image:${disp_ref} kind=aged-unused-image age=${age}s floor=${min_age_s}s"
            continue
        fi

        if ! ps_read; then
            UNMEASURABLE=$((UNMEASURABLE + 1))
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   image:${disp_ref} reason=toctou:ps-unreadable (the census could not be re-read immediately before image removal)"
            continue
        fi
        if [ -n "$refs" ] && ps_holds_any "$refs"; then
            KEPT=$((KEPT + 1))
            log_line "reap-docker: KEPT   image:${disp_ref} reason=toctou:live-process (a process table entry names this image tag)"
            continue
        fi

        img_removed=0
        if [ -n "$refs" ]; then
            while IFS= read -r ref; do
                [ -n "$ref" ] || continue
                rm_out="$(dk image rm "$ref" 2>&1)"; _rmrc=$?
                if [ "$_rmrc" -eq 0 ]; then
                    case "$rm_out" in *Deleted:*) RECLAIMED_ANY=1 ;; esac
                    img_removed=1
                    log_line "reap-docker: REAPED image:${ref} kind=aged-unused-image"
                else
                    case "$rm_out" in
                        *"in use"*|*"is using"*|*"conflict"*|*"dependent"*)
                            KEPT=$((KEPT + 1))
                            log_line "reap-docker: KEPT   image:${ref} reason=in-use-refused" ;;
                        *)
                            FAILED=$((FAILED + 1))
                            log_line "reap-docker: ERR    image:${ref} reason=remove-failed rc=${_rmrc} ($(printf '%s' "$rm_out" | head -1))" ;;
                    esac
                fi
            done <<<"$refs"
        else
            rm_out="$(dk image rm "$img_id" 2>&1)"; _rmrc=$?
            if [ "$_rmrc" -eq 0 ]; then
                case "$rm_out" in *Deleted:*) RECLAIMED_ANY=1 ;; esac
                img_removed=1
                log_line "reap-docker: REAPED image:${img_id} kind=aged-unused-image"
            else
                case "$rm_out" in
                    *"in use"*|*"is using"*|*"conflict"*|*"dependent"*)
                        KEPT=$((KEPT + 1))
                        log_line "reap-docker: KEPT   image:${img_id} reason=in-use-refused" ;;
                    *)
                        FAILED=$((FAILED + 1))
                        log_line "reap-docker: ERR    image:${img_id} reason=remove-failed rc=${_rmrc} ($(printf '%s' "$rm_out" | head -1))" ;;
                esac
            fi
        fi
        if [ "$img_removed" = 1 ]; then
            CANDIDATES=$((CANDIDATES + 1))
            REAPED=$((REAPED + 1))
        fi
    done <<<"$seen_ids"
    return 0
}

# arm4_report_dry — the READ-ONLY half of arm 4. `docker system df` is a measurement, not a prune, and a
# WOULD-PRUNE line is emitted ONLY when the daemon itself reports reclaimable space: a blanket "would
# prune" on a box with nothing to free is the cry-wolf shape that trains an operator to ignore the line.
arm4_report_dry() {
    local dft dft_kind dft_reclaim
    dft="$(dk system df --format '{{.Type}}	{{.Reclaimable}}' 2>/dev/null)"
    if [ -z "$dft" ]; then
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "reap-docker: ⚠️  ARM4 images/build-cache NOT measured — 'docker system df' did not answer; the reclaimable figure is UNKNOWN, not 0"
        return 0
    fi
    while IFS='	' read -r dft_kind dft_reclaim; do
        [ -n "$dft_kind" ] || continue
        [ "$(_size_nonzero "${dft_reclaim%% *}")" = 1 ] || continue
        case "$dft_kind" in
            Images)
                CANDIDATES=$((CANDIDATES + 1))
                log_line "reap-docker: WOULD-PRUNE kind=images reclaimable=${dft_reclaim} (would run: image prune -af --filter until=${REAP_DOCKER_IMAGE_MIN_AGE_HOURS}h --filter label!=ci.persist=true)" ;;
            'Build Cache')
                CANDIDATES=$((CANDIDATES + 1))
                log_line "reap-docker: WOULD-PRUNE kind=build-cache reclaimable=${dft_reclaim} (would run: builder prune -af --filter until=${REAP_DOCKER_CACHE_MIN_AGE_HOURS}h)" ;;
        esac
    done <<<"$dft"
    arm4_reap_aged_unused_images dry
    return 0
}

# ── ARM 4: aged unused IMAGES + aged BuildKit BUILD CACHE (aged past the until= bound) ─────────
# ⛔ THE `until=` FILTER IS THE WHOLE POINT. The hourly `cloud-cell-doctor.sh` sweep ran
# `docker image prune -af` with NO grace period and NO `label!=ci.persist=true`, i.e. it raced live CI
# image pulls and wiped images a job was about to use. `until=<h>h` gives a concurrent pull a window,
# and the label filter is the documented opt-out for an image a job pins. Both filters are on the
# command line; there is no code path here that prunes an image without them.
arm4_images_and_cache() {
    local img_log cache_log _irc=0 _crc=0
    # ONE ANCHORABLE GUARD: the prune verbs below are unreachable in a dry run (and the suite mutates
    # this line to prove the reading path is not merely cosmetic).
    if is_dry; then arm4_report_dry; return 0; fi
    img_log="$(dk image prune -af --filter "until=${REAP_DOCKER_IMAGE_MIN_AGE_HOURS}h" --filter 'label!=ci.persist=true' 2>&1)"; _irc=$?
    if [ "$_irc" -ne 0 ]; then
        FAILED=$((FAILED + 1))
        log_line "reap-docker: ERR    kind=images reason=prune-failed rc=${_irc} ($(printf '%s' "$img_log" | head -1))"
    elif [ "$(reclaimed_any "$img_log")" = 1 ]; then
        RECLAIMED_ANY=1
        CANDIDATES=$((CANDIDATES + 1))
        log_line "reap-docker: REAPED kind=images until=${REAP_DOCKER_IMAGE_MIN_AGE_HOURS}h label!=ci.persist=true"
    else
        log_line "reap-docker: nothing to prune kind=images (docker reported 0B — every image is newer than ${REAP_DOCKER_IMAGE_MIN_AGE_HOURS}h or in use)"
    fi
    # Docker 29 / containerd snapshotter returns 0B from `label!=ci.persist=true` for images whose
    # Config.Labels is null; explicitly check and remove aged unused unlabelled images.
    arm4_reap_aged_unused_images apply
    cache_log="$(dk builder prune -af --filter "until=${REAP_DOCKER_CACHE_MIN_AGE_HOURS}h" 2>&1)"; _crc=$?
    if [ "$_crc" -ne 0 ]; then
        FAILED=$((FAILED + 1))
        log_line "reap-docker: ERR    kind=build-cache reason=prune-failed rc=${_crc} ($(printf '%s' "$cache_log" | head -1))"
    elif [ "$(reclaimed_any "$cache_log")" = 1 ]; then
        RECLAIMED_ANY=1
        CANDIDATES=$((CANDIDATES + 1))
        log_line "reap-docker: REAPED kind=build-cache until=${REAP_DOCKER_CACHE_MIN_AGE_HOURS}h"
    else
        log_line "reap-docker: nothing to prune kind=build-cache (docker reported 0B)"
    fi
    return 0
}

# ── the sweep ─────────────────────────────────────────────────────────────────────────────────
# ONE `docker volume ls` for arms 2 and 3; an unreadable listing is an ABSTENTION, not "no volumes".
# ⛔ ONE CALL, ONE ANSWER. The listing's OUTPUT and its STATUS come from the same invocation: asking
# twice is two answers to one question, and the second can disagree with the population arms 2/3 walk.
ARM2_VOLUMES_LISTING="$(dk volume ls --filter dangling=true --format '{{.Name}}' 2>/dev/null)"
_vrc=$?
_vols_ok=0
[ "$_vrc" -eq 0 ] && _vols_ok=1
if [ "$_vols_ok" != 1 ]; then
    UNMEASURABLE=$((UNMEASURABLE + 1))
    ARM2_VOLUMES_LISTING=""
    log_line "reap-docker: ⚠️  the dangling-volume census could not be read — the volume population is UNKNOWN, not empty (arms 2 and 3 did nothing)"
fi

arm1_containers
if [ "$_vols_ok" = 1 ]; then
    arm2_volumes
    arm3_anonymous_prune
else
    CENSUS="partial"
fi
arm4_images_and_cache

# ── the ledger ────────────────────────────────────────────────────────────────────────────────
# ⛔ `census=partial` WHENEVER SOMETHING COULD NOT BE MEASURED AND THERE WAS NO FATAL ERROR. Without
# it, one unreadable probe would leave a pass printing `census=ok ... unmeasurable=3`, i.e. a clean
# verdict over three abstentions — the exact shape this class exists to remove.
if [ "$UNMEASURABLE" -gt 0 ] && [ "$CENSUS" = ok ]; then CENSUS="partial"; fi
if [ "$FAILED" -gt 0 ]; then PASS_RC=4; fi
if is_dry && [ "$CANDIDATES" -gt 0 ] && [ "$PASS_RC" = 0 ]; then PASS_RC=5; fi

log_line "reap-docker: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=${CANDIDATES} reaped=${REAPED} kept=${KEPT} unmeasurable=${UNMEASURABLE} failed=${FAILED} reclaimed_any=${RECLAIMED_ANY} root_dir=${ROOT_DIR} volumes=$([ "$VOLUMES" = 1 ] && printf armed || printf disarmed) server_major=${SERVER_MAJOR:-unreadable} buildx_min_age=${REAP_DOCKER_BUILDX_MIN_AGE_SECONDS}s volume_min_age=${REAP_DOCKER_VOLUME_MIN_AGE_SECONDS}s image_hours=${REAP_DOCKER_IMAGE_MIN_AGE_HOURS}h cache_hours=${REAP_DOCKER_CACHE_MIN_AGE_HOURS}h"
exit "$PASS_RC"
