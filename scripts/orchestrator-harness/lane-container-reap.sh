#!/usr/bin/env bash
# lane-container-reap.sh — remove a lane's private test-DB container ONLY when the lane is provably gone (#2868).
#
# WHY THIS EXISTS (measured 2026-10-26, pi-cell-4)
# A lane mints private test databases — `tools/test_lane.py`'s `fdb-lane-*` FalkorDB isolation
# container (tortoise#5084) and hand-made `*-pg`/`*-fdb` Postgres/FalkorDB instances — and NOTHING
# removes them when the lane dies. The tortoise tool's own `reap_orphans()` runs only from inside a
# live worktree's `start()`/`uri()`, so a lane whose worktree is removed never triggers it; the
# hand-made `*-pg`/`*-fdb` databases have no reaper at all. Measured on this box: 27 leaked containers
# (up to 4 days) survived a hand reap, each holding a published port (a full port range refuses every
# new lane) and disk (ENOSPC kills lanes mid-work). A hand-kill is not a fix.
#
# THE POLICY — a container is removed ONLY when its owning lane is provably gone, by THREE proofs,
# ALL required and each re-read at the moment of removal (fail-closed: any uncertainty ⇒ report, do
# not reap):
#   1. AGE        the container is older than MIN_AGE (default 14400s = 4h, the issue-claim TTL
#                 ceiling — a lane inside one full working period must never read as dead).
#   2. NO LIVE PROCESS   no process's command line names the container (its exact name, or the owning
#                 token derived from it), after EXCLUDING the reaper's own process tree (its invoking
#                 agent, its probes, and its greps all carry the names on their own command lines —
#                 see `self_pids`). An unreadable `ps` removes NOTHING.
#   3. OWNERSHIP GONE    the ownership record for the lane is absent:
#        * `fdb-lane-<slug>`      → the slug is ABSENT from `git worktree list` (the owning worktree
#                                   is gone). Same ownership proof as tortoise's reap_orphans (#8180).
#        * a name carrying a PR N  → no claim ref for that PR in the claims snapshot
#                                   (`refs/claims/N-*` or `refs/claims/pr-N`).
#        * a `ci` container        → no `Runner.Worker` can own it: every live worker's START is later
#                                   than the container's creation, by at least REAP_CI_CLOCK_MARGIN_S.
#        * any other name          → ownership is UNKNOWN; reported, never reaped.
#
# THE `ci` POPULATION (agent-infra#4435). CI provisioners mint their own test databases, and their names
# carry the PROVISIONER's issue number, not a PR: `tortoise/.github/actions/falkordb-provision/
# provision.sh` names them `falkordb-6673-pw-*` / `falkordb-6673-legacy-*` and labels them
# `tortoise-ci-falkordb`, and `postgres-provision/provision.sh` labels `tortoise-ci-postgres`. Reading
# `6673` as a PR claim key made the whole family `keep claim-snapshot-missing` on a standalone runner
# (`pi-runner`), which has no orchestrator snapshot at all — 4 containers leaked for 8-9 days there and
# 28 ran on `pi-cell-5`. So the label OR the name prefix classifies them `ci`, and their ownership proof
# is the CI runner's own: a container older than EVERY live `Runner.Worker` cannot be in use by one.
# `--ci-only` is the mode a standalone runner host needs: it never resolves a repo, never reads the
# worktree list or the claim snapshot, and keeps every non-`ci` container untouched.
#
# WHAT IS NOT A CANDIDATE AT ALL
#   * the shared long-lived instances (`falkordb`, `falkordb-16379`, `fdb-6599`, `w6213-fdb`) are
#     PROTECTED — same list as tortoise's PROTECTED_NAMES — and never matched by a managed pattern.
#   * a name outside the managed patterns (`fdb-lane-*`, `*-pg`/`pg`/`*-fdb`/`fdb`/`*-postgres`/
#     `*-falkordb`, `falkordb-<N>-*`, `tortoise-ci-*`) is not a lane database and is never touched.
#
# --dry-run is the DEFAULT; --apply arms deletion. A claim that is present (even expired) KEEPS the
# container — expiry is claim-reaper.sh's job, not this tool's; a stale snapshot is a KEEP, never a
# permission to delete.
#
# ⛔ SCHEDULING (agent-infra#3372). For two weeks this reaper was built, mutation-tested, documented and
# NEVER INVOKED: its own `git grep` found only a registry declaration, and 51 `fdb-lane-*` containers
# accumulated on the Mac over 7 days. It is now delivered by the farm (`pi-bootstrap/setup.sh`) and run
# hourly by `scripts/install-lane-container-reap-timer.sh` (`eldato-lane-container-reap.timer` on Linux,
# `com.eldato.lane-container-reap` on macOS) with `--apply`, and the SAME data is reported by
# `tools/fleet/fleet-health.py`, which counts over-age `fdb-lane-*` containers independently of this
# pass record — because a scheduler that is installed-but-unloaded and a pass that writes a green
# record over an unreadable daemon are both shapes that print fine.
#
# WHY THE PASS RECORD AND THE LOG MATTER. A launchd/systemd unit discards stdout. Before #3372 the
# per-container reasons existed only on stdout, so "why was this container kept" was unanswerable after
# the fact. Every verdict now goes through `emit_line()`, which writes to the durable log as well, and
# the pass writes an atomically-renamed `lane-container-reap.status` sidecar the scheduler's `--status`
# and fleet-health read.
#
# Usage:
#   lane-container-reap.sh [--dry-run|--apply] [--repo PATH] [--min-age S] [--json] [--ci-only]
#
# Env seams (tests use them; operators rarely should):
#   LANE_CONTAINER_DOCKER_BIN   docker  (default: docker)
#   LANE_CONTAINER_PS_BIN       ps      (default: ps)
#   LANE_CONTAINER_GIT_BIN      git     (default: git)
#   LANE_CONTAINER_SHA1_BIN     an explicit SHA-1 tool (default: resolve sha1sum, then `shasum -a 1`)
#   LANE_CONTAINER_DATE_BIN     date    (default: date) — an EXPLICIT pin is authoritative and never
#                               falls through to gdate/python (so a failing-date shim stays a failing date)
#   LANE_CONTAINER_REPO         repo whose worktrees own `fdb-lane-*` (no default: see REPO below)
#   LANE_CONTAINER_REPO_SLUG_LIB  explicit path to repo-slug.sh (default: resolved beside/farmed)
#   LANE_CONTAINER_CLAIM_SNAPSHOT   path to the claims snapshot TSV (default: $O/state/claims-snapshot)
#   LANE_CONTAINER_MIN_AGE      age floor, seconds (default 14400)
#   LANE_CONTAINER_CI_ONLY      1 = standalone CI runner mode: only `ci` containers are judged, and no
#                               repo/worktree/claim read is attempted (default 0; mutually exclusive
#                               with --repo)
#   REAP_CI_CLOCK_MARGIN_S      seconds of clock slack allowed between a `Runner.Worker` start and a
#                               CI container's creation when deciding ownership (default 60)
#   LANE_CONTAINER_DRY_RUN      1 = report only (default), 0 = armed
#   LANE_CONTAINER_NOW          epoch seconds (tests pin the clock)
#   LANE_CONTAINER_STATE_DIR    state dir (default $HOME/.pi/agent/state)
#   LANE_CONTAINER_STATE_DIR_FALLBACKS  colon-separated tmpfs candidates used when the configured
#                               state dir is unwritable (default
#                               "${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/pi-lane-container-reap}:${LANE_CONTAINER_TMPFS_ROOT:-/dev/shm}/pi-lane-container-reap-<uid>");
#                               an EMPTY value disables the fallback and restores the hard refusal
#   LANE_CONTAINER_TMPFS_ROOT   tmpfs root for the default fallback and canonical lock (default /dev/shm)
#   LANE_CONTAINER_LOG          durable pass log (default $STATE_DIR/lane-container-reap.log;
#                               an EXPLICIT empty value disables file logging)
#   LANE_CONTAINER_STATUS       pass record (default $STATE_DIR/lane-container-reap.status)
#   LANE_CONTAINER_LOCK_FILE    overlap lock (default $STATE_DIR/lane-container-reap.lock, or the
#                               canonical tmpfs lock when the state dir fell back)
#   LANE_CONTAINER_LOCK_STALE   seconds after which a lock with a dead/invalid holder is reclaimed
#                               (default 1800)
#   LANE_CONTAINER_LOG_MAX_LINES  trim the log to half this when it grows past it (default 2000)
#   BOUNDED_LIB                 explicit path to scripts/lib/bounded.sh (default: resolved beside/farmed)
#   LANE_CONTAINER_TIMEOUT_BIN  explicit timing-out binary, pinning scripts/lib/bounded.sh's
#                               TB_TIMEOUT_BIN (default: unset — bounded.sh resolves timeout→gtimeout→
#                               its internal watchdog, which is the only mechanism macOS has)
#   LANE_CONTAINER_READ_TIMEOUT bound for one external read, seconds (default 60)
#
# Exit codes: 0 pass completed, 2 usage, 3 fail-closed abort (a read failed; nothing removed),
#             4 pass completed but at least one removal FAILED, 6 deferred (another pass holds the lock).
set -uo pipefail

SCRIPT_NAME="lane-container-reap.sh"
ISSUE_REF="#2868"

DOCKER_BIN="${LANE_CONTAINER_DOCKER_BIN:-docker}"
PS_BIN="${LANE_CONTAINER_PS_BIN:-ps}"
GIT_BIN="${LANE_CONTAINER_GIT_BIN:-git}"
SHA1_PIN="${LANE_CONTAINER_SHA1_BIN:-}"
DATE_BIN="${LANE_CONTAINER_DATE_BIN:-date}"
# ⛔ WHETHER THE PIN WAS EXPLICIT IS ITS OWN FACT. `TIMEOUT_BIN` has a default spelling, so the
# resolved value cannot answer "did the caller pin one?" — and bounded.sh's contract says an explicit
# pin is AUTHORITATIVE (a wrong pin is named, never silently replaced by a different mechanism).
TIMEOUT_BIN="${LANE_CONTAINER_TIMEOUT_BIN:-timeout}"
TIMEOUT_BIN_SET="${LANE_CONTAINER_TIMEOUT_BIN:+1}"
READ_TIMEOUT="${LANE_CONTAINER_READ_TIMEOUT:-60}"
MIN_AGE="${LANE_CONTAINER_MIN_AGE:-14400}"
# ⛔ `--ci-only` IS STRICTLY EXPLICIT AND MUTUALLY EXCLUSIVE WITH `--repo` (agent-infra#4435). The bare
# invocation keeps #1974's refusal intact: a mode that silently picked itself would be the "derived value
# replaced a declared one" shape that gate exists to refuse.
CI_ONLY="${LANE_CONTAINER_CI_ONLY:-0}"
DRY="${LANE_CONTAINER_DRY_RUN:-1}"
NOW="${LANE_CONTAINER_NOW:-}"
REPO="${LANE_CONTAINER_REPO:-${REPO:-}}"
# ⛔ REPO HAS NO PATH DEFAULT (agent-infra#1974). This line used to read
# `REPO="${LANE_CONTAINER_REPO:-${REPO:-$PWD}}"`, and the gate that forbids a private default
# (`check-single-source.sh`'s REPO arm) calls the `$PWD` spelling the WORST of the shapes it refuses:
# under launchd `$PWD` is `/`, a REAL directory that is not a repo, so the pass got past every
# existence check and died later as "not a git repository: /", nowhere near the cause. The cwd is now
# a CANDIDATE to the box's ONE resolver, which uses it only after PROVING it is a git checkout, says
# which value it derived, and otherwise refuses by name. A `--repo` DECLARES a checkout and clears the
# candidate list, so `--repo ""` is a refusal rather than a licence to use the invoker's cwd
# (agent-infra#1974 point 3: a declared value is never replaced by a derived one).
REPO_CANDIDATES="$PWD"
# ⛔ THE SELF PATH MUST SURVIVE A PIPED LAUNCH (agent-infra#4012). On macOS the unit starts this file
# through `pi-reap-worktrees-launchd.py` (TCC is per-binary: a launchd-spawned bash cannot read a repo
# under ~/Documents), which feeds it to `bash -s` and exports HARNESS_SCRIPT_PATH. Under `bash -s`,
# `$0` is literally `bash` and `BASH_SOURCE[0]` is EMPTY, so the old `dirname "${BASH_SOURCE[0]:-$0}"`
# resolved `SELF_DIR=/` — every sibling lookup (repo-slug.sh, lib/bounded.sh) then failed on ., and the
# pass read as a clean no-op. Prefer the launcher's absolute path, and accept a BASH_SOURCE that
# actually names a file; never fall back to `$0`.
_SELF="${HARNESS_SCRIPT_PATH:-}"
if [ -z "$_SELF" ]; then
    _SELF="${BASH_SOURCE[0]:-}"
    [ -f "$_SELF" ] || _SELF=""
fi
SELF_DIR=""
[ -n "$_SELF" ] && SELF_DIR="$(cd "$(dirname "$_SELF")" 2>/dev/null && pwd -P)"
CLAIM_SNAP="${LANE_CONTAINER_CLAIM_SNAPSHOT:-${O:-$HOME/orchestrator}/state/claims-snapshot}"
# ⛔ `-` NOT `:-` FOR THE LOG: an EXPLICIT empty value is how the test suite disables file logging, and
# `:-` would silently substitute the default over it.
# Record which paths the operator PINNED, so a full-disk fallback never replaces an explicit seam.
LOG_ENV_SET=0;    [ -n "${LANE_CONTAINER_LOG+set}" ] && LOG_ENV_SET=1
STATUS_ENV_SET=0; [ -n "${LANE_CONTAINER_STATUS+set}" ] && STATUS_ENV_SET=1
LOCK_ENV_SET=0;   [ -n "${LANE_CONTAINER_LOCK_FILE+set}" ] && LOCK_ENV_SET=1
STATE_DIR="${LANE_CONTAINER_STATE_DIR:-${HOME:-/tmp}/.pi/agent/state}"
STATE_DIR_PRIMARY="$STATE_DIR"
STATE_DIR_PRIMARY_NOTE=""
LOG="${LANE_CONTAINER_LOG-$STATE_DIR/lane-container-reap.log}"
STATUS_FILE="${LANE_CONTAINER_STATUS-$STATE_DIR/lane-container-reap.status}"
LOCK_FILE="${LANE_CONTAINER_LOCK_FILE:-$STATE_DIR/lane-container-reap.lock}"
# ⛔ A FULL `/` MUST NOT STOP THIS REAPER (#4361, measured 2026-12-19 on pi-cell-4 at 0 bytes free):
# the pass refused to start because it could not create its lock under $HOME/.pi/agent/state. Like
# disk-reaper.sh's #2443 fallback, the state dir (lock/log/record/scratch) moves to a writable tmpfs
# candidate and the pass DISCLOSES it; with nothing writable anywhere it still refuses, naming every
# candidate. The canonical lock path is derived from the tmpfs root alone (no uid, no candidate choice),
# so a healthy pass and a fallback pass contend on one name in both orderings.
CANONICAL_LOCK_DIR="${LANE_CONTAINER_TMPFS_ROOT:-/dev/shm}/pi-lane-container-reap"
STATE_DIR_FALLBACKS="${LANE_CONTAINER_STATE_DIR_FALLBACKS-${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/pi-lane-container-reap}:${LANE_CONTAINER_TMPFS_ROOT:-/dev/shm}/pi-lane-container-reap-$(id -u 2>/dev/null || printf 0)}"
# 30 min. ⛔ NOT an `*_AGE` name and not a `REAP_*` bound: `heartbeat-progress-edges.ts` registers every
# uppercase `_AGE`/`_AGE_MS`/... bound the harness ships, so a new one would be an UNREGISTERED bound
# (its reverse scan reddens). "Stale" is the right word for a lock anyway.
LOCK_STALE_LIMIT="${LANE_CONTAINER_LOCK_STALE:-1800}"
# ⛔ THE CLOCK SLACK BETWEEN A `Runner.Worker` START AND A CONTAINER'S CREATION (agent-infra#4435), in
# seconds, and ONE declaration of it (the registry's forward scan requires exactly that). It exists
# because `{{.Created}}` and `ps etime=` are read on either side of a boundary: a worker that started in
# the same second a container was created may well own it, so the proof needs a margin rather than an
# exact comparison. Registered in `extensions/shared/heartbeat-progress-edges.ts` (axis `reap`).
REAP_CI_CLOCK_MARGIN_S="${REAP_CI_CLOCK_MARGIN_S:-60}"
# ⛔ THE CLAIM SNAPSHOT'S FRESHNESS BOUND IS THE SIBLING'S, BY NAME (#2466, review P1). `claims.sh`
# declares it and `extensions/shared/heartbeat-progress-edges.ts` registers it; a SECOND bound for the
# same question is how two readers come to disagree about whether the same file is evidence. 900 s ≈
# 3.75 cycles at the shipped CYC=240.
CLAIM_SNAPSHOT_MAX_AGE="${CLAIM_SNAPSHOT_MAX_AGE:-900}"
case "${CLAIM_SNAPSHOT_MAX_AGE:-}" in
  ''|*[!0123456789]*|0*) CLAIM_SNAPSHOT_MAX_AGE=900 ;;
  *) [ "${#CLAIM_SNAPSHOT_MAX_AGE}" -le 9 ] || CLAIM_SNAPSHOT_MAX_AGE=900 ;;
esac
LOG_MAX_LINES="${LANE_CONTAINER_LOG_MAX_LINES:-2000}"
LOCK_HELD=0
RECLAIM_LOCK_HELD=0
SCRATCH=""

# The shared instances that must never be removed (tortoise tools/test_lane.py::PROTECTED_NAMES).
PROTECTED="falkordb falkordb-16379 fdb-6599 w6213-fdb"

DRY_RUN=1
APPLY=0
JSON=0
REPO_FLAG_GIVEN=0
REMOVED=0
KEPT=0
ABSTAINED=0
FAILED=0
SELF_PID="$$"

# _iso_from_epoch <epoch> — a UTC timestamp for the log/record. Empty when the host's date(1) cannot
# render one (BSD wants `-r`, GNU wants `-d @`), so the caller falls back to the raw epoch rather than
# printing a blank field a reader would read as "no time".
_iso_from_epoch() {
    local e="${1:-}" out
    is_num "$e" || return 0
    out="$("$DATE_BIN" -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
    case "$out" in ''|*[!0-9T:Z-]*) out="" ;; esac
    if [ -z "$out" ]; then
        out="$("$DATE_BIN" -u -r "$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
        case "$out" in ''|*[!0-9T:Z-]*) out="" ;; esac
    fi
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
}

log_line() { printf '%s\n' "$*"; log "$*"; }
log() {
    [ -n "$LOG" ] || return 0
    local d ts
    d="$(dirname "$LOG")"
    [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || return 0
    ts="$(_iso_from_epoch "$(now_epoch)")"
    [ -n "$ts" ] || ts="epoch=$(now_epoch)"
    printf '%s\t%s\n' "$ts" "$*" >> "$LOG" 2>/dev/null || true
    return 0
}

# emit_line <line> — ONE verdict, on BOTH surfaces. stdout is what a human running it sees; the log is
# what survives a scheduled pass whose unit discards stdout (#3372's audit-trail requirement). Under
# `--json` stdout stays pure JSON, so the log is the only record there.
emit_line() {
    [ "$JSON" = "1" ] || printf '%s\n' "$*"
    log "$*"
    return 0
}

# trim_log — bound the log's growth. A reaper that runs hourly for a year must not become a disk
# problem itself: past LOG_MAX_LINES lines, keep the newest half (atomically, via rename, so a
# concurrent reader never sees a partial file).
trim_log() {
    [ -n "$LOG" ] || return 0
    [ -f "$LOG" ] || return 0
    local n tmp
    n="$(wc -l < "$LOG" 2>/dev/null | tr -d ' ')"
    is_num "${n:-}" || return 0
    [ "$n" -gt "$LOG_MAX_LINES" ] || return 0
    tmp="$LOG.trim.$$"
    tail -n "$((LOG_MAX_LINES / 2))" "$LOG" > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 0; }
    mv -f "$tmp" "$LOG" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    return 0
}

# write_status <rc> <ok> <candidates> <detail> — the pass record, key=value like disk-reaper.status and
# harness-apply.status so `install-lane-container-reap-timer.sh --status` and fleet-health need no parser.
# ⛔ ONLY THE LOCK HOLDER WRITES IT. A deferred pass (rc 6) must not overwrite the record of the pass
# that is actually running — and, worse, must not refresh a WEDGED holder's record's timestamp, which is
# the only evidence that it is wedged.
write_status() {
    local rc="$1" ok="$2" cand="$3" detail="$4" dir tmp e
    [ "$LOCK_HELD" = "1" ] || return 0
    [ -n "$STATUS_FILE" ] || return 0
    dir="$(dirname "$STATUS_FILE")"
    [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || return 1
    tmp="$STATUS_FILE.tmp.$$"
    e="$(now_epoch)"
    {
        printf 'epoch=%s\n' "$e"
        printf 'at=%s\n' "$(_iso_from_epoch "$e")"
        printf 'rc=%s\n' "$rc"
        printf 'ok=%s\n' "$ok"
        printf 'mode=%s\n' "$([ "$APPLY" = "1" ] && echo apply || echo dry-run)"
        # ⛔ `scope` ANSWERS A QUESTION `repo=` CANNOT (agent-infra#4435): under `--ci-only` the record's
        # `repo=` is empty BY DESIGN, and a reader that took an empty repo as "the pass could not find
        # one" would alarm on every standalone runner host. "ci-only" says the emptiness is the mode.
        printf 'scope=%s\n' "$([ "$CI_ONLY" = "1" ] && echo ci-only || echo all)"
        printf 'repo=%s\n' "$REPO"
        printf 'candidates=%s\n' "$cand"
        printf 'removed=%s\n' "$REMOVED"
        printf 'kept=%s\n' "$KEPT"
        printf 'abstained=%s\n' "$ABSTAINED"
        printf 'failed=%s\n' "$FAILED"
        printf 'watchdog=%s\n' "${TB_TIMEOUT_KIND:-unresolved}"
        if [ -n "$STATE_DIR_PRIMARY_NOTE" ]; then
            printf 'state_dir=%s\n' "$STATE_DIR"
            printf 'state_dir_primary=%s\n' "$STATE_DIR_PRIMARY"
        fi
        printf 'detail=%s\n' "$detail"
    } > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    mv -f "$tmp" "$STATUS_FILE" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    return 0
}

usage() {
    printf '%s\n' \
        "$SCRIPT_NAME — remove a lane's private test-DB container only when the lane is provably gone ($ISSUE_REF)" \
        "" \
        "Usage:" \
        "  $SCRIPT_NAME [--dry-run] [--repo PATH] [--min-age S] [--json]   report what WOULD be removed" \
        "  $SCRIPT_NAME --apply [--repo PATH] [--min-age S] [--json]       armed pass"
    cat <<'EOF'

  --dry-run     report only (the default)
  --apply       arm deletion (or env LANE_CONTAINER_DRY_RUN=0)
  --repo PATH   repo whose worktrees own fdb-lane-* containers (no default; a proven checkout of the
                box's REPO, else the invoking cwd when THAT is a checkout)
  --min-age S   age floor in seconds (default 14400)
  --ci-only     standalone CI runner mode: judge ONLY the `ci` population (containers labelled
                tortoise-ci-falkordb/tortoise-ci-postgres, or named falkordb-6673-pw-* /
                falkordb-6673-legacy-* / tortoise-ci-*) against `Runner.Worker` liveness and age. Never
                resolves a repo, never reads the worktree list or the claim snapshot, and keeps every
                other container untouched. Mutually exclusive with --repo.

A container is removed ONLY when ALL three proofs hold: it is older than the age floor; no process's
command line names it (or its owning token), after excluding the reaper's own process tree; and its
owner is gone — the fdb-lane-* slug is absent from git worktree list, the PR its name carries has no
claim in the claims snapshot, or (for the `ci` population) no live `Runner.Worker` started after it.
Fail-closed: an unreadable ps / git / snapshot / process age removes NOTHING (exit 3). A protected
shared instance is never a candidate. A name outside the managed patterns is never touched.
EOF
}

is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
now_epoch() { if is_num "$NOW"; then printf '%s' "$NOW"; else "$DATE_BIN" +%s; fi; }

# ── portable digests and timestamps ─────────────────────────────────────────────────────────────
# sha1_hex — stdin -> a hex SHA-1 on stdout. macOS ships `shasum`, not `sha1sum`; an explicit pin is
# authoritative (a pin that is wrong is NAMED, never silently swapped for another tool).
sha1_hex() {
    if [ -n "$SHA1_PIN" ]; then
        "$SHA1_PIN" 2>/dev/null
        return $?
    fi
    if command -v sha1sum >/dev/null 2>&1; then sha1sum 2>/dev/null; return $?; fi
    if command -v shasum >/dev/null 2>&1; then shasum -a 1 2>/dev/null; return $?; fi
    return 1
}

# ⛔ WHY FOUR PARSERS (#3372). `docker inspect -f '{{.Created}}'` is Go's RFC3339Nano: any number of
# fractional digits from 1 to 9. `date -u -d` is GNU-only — on macOS it fails with `illegal option -- d`,
# and the OLD code above silently turned that into an empty epoch, which `classify()` reported as
# `keep unreadable-age` for EVERY container and the pass still exited 0. That is the whole defect on
# the box that leaked 51 containers: the reaper was scheduled-adjacent and inert.
_parse_gnu() { # <date-bin> <ts>
    local out
    out="$("$1" -u -d "$2" +%s 2>/dev/null)"
    is_num "${out:-}" || return 1
    printf '%s\n' "$out"
    return 0
}
_parse_bsd() { # <date-bin> <ts> — strip sub-second precision first (BSD %s takes whole seconds)
    local trimmed out
    trimmed="$(printf '%s' "$2" | sed -E 's/\.[0-9]+Z$/Z/; s/\.[0-9]+$//')"
    out="$("$1" -ju -f "%Y-%m-%dT%H:%M:%SZ" "$trimmed" +%s 2>/dev/null)"
    if is_num "${out:-}"; then printf '%s\n' "$out"; return 0; fi
    out="$("$1" -ju -f "%Y-%m-%d %H:%M:%S" "$trimmed" +%s 2>/dev/null)"
    if is_num "${out:-}"; then printf '%s\n' "$out"; return 0; fi
    return 1
}
# Python fallback. ⛔ THE FRACTION IS STRIPPED WHOLE, NOT TRUNCATED TO SIX DIGITS: `datetime.fromisoformat`
# accepts EXACTLY 3 or 6 fractional digits before CPython 3.11, so Go's `.5Z`/`.12Z`/`.12345Z` (real
# docker output) raise ValueError there — and the ship-default macOS Python is 3.9. Sub-second precision
# cannot change an age verdict measured in hours, so dropping it is lossless for this use.
_parse_py() { # <ts>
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
    is_num "${out:-}" || return 1
    printf '%s\n' "$out"
    return 0
}

# parse_iso_epoch <ts> — integer epoch on stdout, rc 1 when NO parser could read it (fail closed: the
# caller reports `unreadable-age` and never reaps on an unreadable age).
parse_iso_epoch() {
    local ts="${1:-}"
    [ -n "$ts" ] || return 1
    if [ -n "${LANE_CONTAINER_DATE_BIN:-}" ]; then
        # An EXPLICIT pin is authoritative in BOTH directions: a shim that cannot parse must stay a
        # failing date, not be quietly replaced by gdate/python behind the test's back.
        if _parse_gnu "$DATE_BIN" "1970-01-01T00:00:00Z" >/dev/null 2>&1; then
            _parse_gnu "$DATE_BIN" "$ts"
            return $?
        fi
        # BSD is only claimed when it parses a VALID stamp AND REFUSES an invalid one — a shim whose
        # catch-all arm answers everything would otherwise masquerade as BSD date.
        if _parse_bsd "$DATE_BIN" "1970-01-01T00:00:00Z" >/dev/null 2>&1 \
           && ! _parse_bsd "$DATE_BIN" "not-a-date" >/dev/null 2>&1; then
            _parse_bsd "$DATE_BIN" "$ts"
            return $?
        fi
        return 1
    fi
    _parse_gnu "$DATE_BIN" "$ts" && return 0
    if command -v gdate >/dev/null 2>&1; then _parse_gnu gdate "$ts" && return 0; fi
    _parse_bsd "$DATE_BIN" "$ts" && return 0
    _parse_py "$ts" && return 0
    return 1
}

# ── managed-name classification ─────────────────────────────────────────────────────────────────
is_protected() {
    case " $PROTECTED " in *" $1 "*) return 0 ;; esac
    return 1
}

# pr_from_name <name> — the FIRST run of 3+ consecutive digits, or "" when there is none.
# 3 digits is the floor for a PR number: a single digit ("r5edges") is a lane SLUG, not a PR, and
# must not be mistaken for a claim key. ⛔ FIRST, not last: a `falkordb-6673-…-2007164-25543` name
# carries the PR (6673) AND trailing run-ids/seeds/pids, and a greedy `.*([0-9]{3,})` captures the
# TRAILING digits — so the claim key would be the pid, never the PR.
pr_from_name() {
    printf '%s\n' "$1" | sed -nE 's/^[^0-9]*([0-9]{3,}).*/\1/p' | head -1
}

# population <name> [ci_flag] — "ci<TAB>" | "worktree<TAB>slug" | "pr<TAB>pr" | "" (outside).
# Never returns "protected": the caller checks is_protected first.
# ⛔ THE TRAILING TAB ON THE `ci` ROW IS LOAD-BEARING: `token="${kind#*$'\t'}"` yields "" only when the
# separator is present, and without it the TOKEN would read back as the literal word `ci` — every process
# whose argv contains "ci" would then be a witness.
# ⛔ THE `ci` ORDER IS THE FIX (agent-infra#4435): `falkordb-6673-*` also matches `falkordb-[0-9]*`, so the
# provisioner families must be checked BEFORE the PR arm or the provisioner's issue number (6673) is read
# as a PR claim. A real PR container (`falkordb-<PR>-*`) is unlabelled and unnamed by those prefixes, so it
# still falls through to `pr`.
population() {
    local n="$1" ci_flag="${2:-0}" tok
    case "$ci_flag" in
        1) printf 'ci\t\n'; return 0 ;;
    esac
    case "$n" in
        falkordb-6673-pw-*|falkordb-6673-legacy-*|tortoise-ci-*) printf 'ci\t\n' ;;
        fdb-lane-*) printf 'worktree\t%s\n' "${n#fdb-lane-}" ;;
        *-pg|*-fdb|*-postgres|*-falkordb|*pg|*fdb)
            tok="$(pr_from_name "$n")"
            [ -n "$tok" ] && printf 'pr\t%s\n' "$tok" ;;
        falkordb-[0-9]*)
            tok="$(pr_from_name "$n")"
            [ -n "$tok" ] && printf 'pr\t%s\n' "$tok" ;;
    esac
    return 0
}

# ── the three proofs ────────────────────────────────────────────────────────────────────────────
# proof_age <created-epoch> <now> — 0 when the container is OLD enough to judge (>= MIN_AGE).
proof_age() {
    local created="$1" now="$2" age
    age=$(( now - created ))
    [ "$age" -ge "$MIN_AGE" ]
}

# proof_no_process <name> <token> <pstable-file> — 0 when NO process command line names either.
# ⛔ The table passed here is ALREADY cleaned of the reaper's own tree, and the caller has already
# proven `ps` readable (main aborts the whole pass otherwise). An EMPTY cleaned table therefore
# means "no foreign process" — the proof PASSES — and must not read as a failed read.
# ⛔ ONE PROCESS, NO PIPELINE (agent-infra#4435). The old shape was two `grep -F` calls per container, and
# the harness refuses a `| grep -q` shape for a reason of its own; a single POSIX awk that strips the
# three leading tab fields (`pid`, `ppid`, `etime`) and uses `index()` is both cheaper and impossible to
# read as SIGPIPE-prone. For the `ci` population the token is empty and only the exact full name counts.
proof_no_process() {
    local name="$1" token="$2" table="$3"
    [ -s "$table" ] || return 0
    awk -F'\t' -v n="$name" -v t="$token" '
        {
            cmd = $0
            sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", cmd)
            if (index(cmd, n) > 0) { found = 1; exit }
            if (t != "" && index(cmd, t) > 0) { found = 1; exit }
        }
        END { exit(found ? 1 : 0) }
    ' "$table"
}

# proof_owner_gone_worktree <slug> <worktree-file> — 0 when no worktree lists this slug.
# ⛔ A MISSING/EMPTY LIST IS A FAILED PROOF (rc 1): an unreadable list is not "owner gone".
proof_owner_gone_worktree() {
    local slug="$1" list="$2"
    [ -s "$list" ] || return 1
    awk -F'\t' -v s="$slug" '$1 == s { found=1 } END { exit !found }' "$list" >/dev/null 2>&1 && return 1
    return 0
}

# proof_no_claim <pr> <snapshot-file> — 0 when the snapshot holds NO claim ref for this PR.
# ⛔ A MISSING/EMPTY SNAPSHOT IS A FAILED PROOF (rc 1): the claim gate is fail-closed.
# ⛔ `#`-PREFIXED LINES ARE NOT REFS. The `#2466` snapshot starts with a tab-delimited header
# (`#claim-snapshot\t<read_at>\t<ok|failed>\t<refs>`); reading one as a ref row is a false claim.
proof_no_claim() {
    local pr="$1" snap="$2"
    [ -s "$snap" ] || return 1
    awk -F'\t' -v p="$pr" '
        $1 !~ /^#/ && $1 ~ ("refs/claims/" p "-") { found = 1 }
        $1 !~ /^#/ && $1 == ("refs/claims/pr-" p) { found = 1 }
        END { exit !found }' "$snap" >/dev/null 2>&1 && return 1
    return 0
}

# ── the `ci` population's ownership proof: `Runner.Worker` causality (agent-infra#4435) ───────
# ⛔ WHY A CENSUS AND NOT A CLAIM. A CI provisioner writes no claim ref: its containers belong to whatever
# `Runner.Worker` run is executing on the host. The monotonic fact available is the START TIME of every
# live worker (`now - etime`): a container CREATED BEFORE every live worker started cannot be in use by
# one, because a worker can only create containers after it exists. A worker that started after the
# container is a lower bound on "somebody else's data", so the margin
# (`REAP_CI_CLOCK_MARGIN_S`) absorbs the sub-second boundary between the two reads.
#
# ci_worker_census <raw-pstable> <now> — "none<TAB>0" | "live<TAB><oldest-worker-start>" |
# "unreadable<TAB>0".
# ⛔ IT READS THE **RAW** TABLE, NOT THE CLEANED ONE. `self_pids` excludes the reaper's own ancestors and
# descendants, and inside a CI job the reaper's ancestor IS a `Runner.Worker` — excluding it would make the
# census answer "none" and certify every container on the host as ownerless. The raw table is the honest
# witness; the exact-name proof still runs on the cleaned one.
# ⛔ MAWK-SAFE REGEXES, NO `{m,n}` INTERVALS (measured: Ubuntu ships `/usr/bin/awk` = mawk 1.3.4, which
# refuses ERE intervals and would make every row unparseable — a silent "unreadable" forever). The three
# POSIX `etime=` shapes are matched literally, and the arithmetic strips leading zeros by string→number
# conversion (awk's own, which is decimal).
# ⛔ `-` ROWS (kernel threads, zombies) ARE NOT `Runner.Worker` ROWS, so they are never parsed: the parse
# happens ONLY after a row matched, and a non-matching row's shape is irrelevant.
ci_worker_census() {
    local raw="$1" now="$2"
    [ -s "$raw" ] || { printf 'unreadable\t0'; return 0; }
    awk -F'\t' -v now="$now" '
        {
            pid = $1; ppid = $2; et = $3
            if (pid !~ /^[0-9]+$/ || ppid !~ /^[0-9]+$/) next
            cmd = $0
            sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/, "", cmd)
            sub(/^[ \t]+/, "", cmd)
            nb = split(cmd, argv, /[ \t]+/)
            if (nb < 1) next
            a0 = argv[1]; sub(/^.*\//, "", a0)
            a1 = (nb > 1 ? argv[2] : ""); sub(/^.*\//, "", a1)
            if (!(a0 == "Runner.Worker" || (a0 == "dotnet" && a1 == "Runner.Worker.dll"))) next
            saw = 1
            secs = -1
            if (et ~ /^[0-9]+:[0-9][0-9]$/) {
                split(et, p, ":"); m = p[1] + 0; s = p[2] + 0
                if (m < 60 && s < 60) secs = m * 60 + s
            } else if (et ~ /^[0-9]+:[0-9][0-9]:[0-9][0-9]$/) {
                split(et, p, ":"); h = p[1] + 0; m = p[2] + 0; s = p[3] + 0
                if (h < 24 && m < 60 && s < 60) secs = h * 3600 + m * 60 + s
            } else if (et ~ /^[0-9]+-[0-9]+:[0-9][0-9]:[0-9][0-9]$/) {
                split(et, p, "-"); d = p[1] + 0; split(p[2], q, ":")
                h = q[1] + 0; m = q[2] + 0; s = q[3] + 0
                if (h < 24 && m < 60 && s < 60) secs = d * 86400 + h * 3600 + m * 60 + s
            }
            if (secs < 0 || secs > now) { bad = 1; next }
            start = now - secs
            # ⛔ `have` IS NOT OPTIONAL: an uninitialised awk variable compares as 0, so `start < oldest`
            # would keep the FIRST row at 0 — and `oldest - margin` then reads as a negative bound, making
            # every container "live" and the reaper permanently inert on the one host it exists for.
            # (Measured by the causality arm of this script own suite before the flag existed.)
            if (!have || start < oldest) { oldest = start; have = 1 }
        }
        END {
            if (bad) { printf "unreadable\t0"; exit 0 }
            if (!saw) { printf "none\t0"; exit 0 }
            printf "live\t%d", oldest
        }
    ' "$raw"
}

# proof_ci_owner_gone <created-epoch> <census> — prints `pass` | `live` | `unreadable`.
# `pass` requires a readable census AND (no live worker, or this container predates every live worker by
# at least the margin). `unreadable` is the caller's cue to ABSTAIN, never to reap.
proof_ci_owner_gone() {
    local created="$1" census="${2:-}" state oldest margin
    state="${census%%$'\t'*}"
    oldest="${census#*$'\t'}"
    case "$state" in
        none) printf 'pass'; return 0 ;;
        live)
            margin="$(( 10#${REAP_CI_CLOCK_MARGIN_S:-60} ))"
            if is_num "${oldest:-}" && [ "$(( 10#$created ))" -lt "$(( 10#$oldest - margin ))" ]; then
                printf 'pass'
            else
                printf 'live'
            fi
            return 0 ;;
    esac
    printf 'unreadable'
    return 0
}

# ── the claims snapshot: ok / missing / failed ──────────────────────────────────────────────────
# claim_snapshot_read <snapfile> — copies $CLAIM_SNAP into <snapfile> and prints the READ state:
#   ok       a non-empty snapshot was read
#   missing  the file genuinely is not there (non-controller hosts; benign, and `fdb-lane-*` still reaps)
#   failed   it EXISTS in some form and could NOT be read: a dangling symlink, a non-traversable parent,
#            a read error, or an existing 0-byte file (a truncated fetch)
# ⛔ THE DISTINCTION IS THE POINT (#3372 of the #2466 class). Before this, a failed fetch and an absent
# one were both an empty file, which `proof_no_claim` read as "no claim" — a FAIL-OPEN licence to delete
# a live lane's database on the strength of a read that never happened.
claim_snapshot_read() {
    local snap="$1" src="$CLAIM_SNAP" p
    if [ -L "$src" ] && [ ! -e "$src" ]; then printf 'failed'; return 0; fi
    p="$(dirname "$src")"
    if [ -e "$p" ]; then
        if [ ! -d "$p" ] || [ ! -x "$p" ]; then printf 'failed'; return 0; fi
    fi
    if [ -e "$src" ]; then
        if ! cat "$src" > "$snap" 2>/dev/null; then printf 'failed'; return 0; fi
        if [ ! -s "$snap" ]; then printf 'failed'; return 0; fi
        printf 'ok'; return 0
    fi
    : > "$snap" 2>/dev/null || { printf 'failed'; return 0; }
    printf 'missing'
    return 0
}

# claim_snapshot_state <snapfile> <read-state> — ok | missing | failed.
claim_snapshot_state() {
    local snap="$1" st="$2" first f2 f3 now age
    case "$st" in
        failed) printf 'failed'; return 0 ;;
        missing) printf 'missing'; return 0 ;;
    esac
    [ -s "$snap" ] || { printf 'missing'; return 0; }
    first="$(head -n 1 "$snap" 2>/dev/null)"
    case "$first" in
        '#claim-snapshot'*)
            f2="$(printf '%s\n' "$first" | awk -F'\t' '{print $2}')"
            f3="$(printf '%s\n' "$first" | awk -F'\t' '{print $3}')"
            [ "$f3" = "ok" ] || { printf 'failed'; return 0; }
            # ⛔ `ok` IS NOT ENOUGH — IT MUST BE AN `ok` READ RECENTLY (review P1, agent-infra#2466).
            # Without this the pass deleted on an `ok` header of ANY age. That is the same fail-open as
            # the failed-fetch case one step later: a claim ACQUIRED SINCE that read is simply not in the
            # file, so its absence reads as freedom, and for the `pr` population the snapshot is the ONLY
            # ownership evidence (nothing in the process table names a `docker run --name x-pg`, so the
            # process proof does not save it). `claims.sh` already refuses a snapshot older than this
            # bound and calls it `claim-unreadable`; this reader now answers the same way.
            is_num "${f2:-}" || { printf 'failed'; return 0; }
            now="$(now_epoch)"
            age=$(( now - 10#$f2 ))
            # A read instant in the FUTURE is a clock jump, not freshness — believing it would freeze
            # the last-good answer for as long as the skew lasts.
            [ "$age" -ge 0 ] || { printf 'failed'; return 0; }
            [ "$age" -le "$CLAIM_SNAPSHOT_MAX_AGE" ] || { printf 'failed'; return 0; }
            printf 'ok'; return 0 ;;
    esac
    # ⛔ HEADERLESS IS NOT EVIDENCE (review P1). A pre-#2466 snapshot carries NO read instant, so its
    # freshness cannot be judged — and "cannot judge" is a FAILED proof, not a pass. The `claims.sh`
    # writer has stamped that header since #2466, so a headerless file on a modern box is a stale or
    # hand-made copy; the fixtures carry a real header for exactly this reason.
    printf 'failed'
    return 0
}

# ── readers (each writes a scratch FILE; rc 1 = the read FAILED) ───────────────────────────────
# docker_list <outfile> — "name<TAB>state<TAB>ci_flag<TAB>created_epoch" per container.
# ⛔ `epoch` IS LAST, DELIBERATELY (agent-infra#4435): `IFS=$'\t' read -r name state ci_flag created`
# collapses an EMPTY middle field, so an empty epoch in position 3 would shift into `ci_flag`. Putting the
# only field that is routinely empty at the END makes the read unambiguous.
# ⛔ ONE `docker ps` CALL, WITH THE LABELS, FED TO ONE AWK. The `ci` classification must see the label
# (`tortoise-ci-falkordb`, `tortoise-ci-postgres`) at the moment of listing, because that is what covers a
# future provisioner whose NAME carries no recognisable prefix; a second `docker ps` for labels would be a
# second reader that can disagree with the first. `state` is normalised to `unknown` when empty (so a tab
# read never collapses on a blank state), `ci_flag` is `1` when EITHER label column is non-empty, and a
# 2-column line (the test stubs, and older formatters) is a valid row with `ci_flag=0`.
# ⛔ UNDER `--ci-only` THE PER-CONTAINER `docker inspect` IS SKIPPED FOR NON-`ci` NAMES: a standalone runner
# host must not pay one docker call per container it will not judge, and the empty epoch it writes is never
# reached (the pass short-circuits those rows before the age test).
# ⛔ AN EMPTY `docker ps -a` IS A CLEAN PASS, NOT A BLIND ONE (#3372). The old `[ -n "$list" ] || return 1`
# read a REACHABLE daemon holding ZERO containers as `CANNOT-VERIFY` exit 3 — so the steady state this
# reaper exists to produce was itself a permanent red alarm, and the alarm is what people learn to ignore.
# A non-zero rc from `docker ps` is still `CANNOT-VERIFY`: that one genuinely could not read.
docker_list() {
    local out="$1" list rc name state ci_flag created epoch prc errf rows pop
    list="$(tb_timeout "$READ_TIMEOUT" "$DOCKER_BIN" ps -a --format '{{.Names}}\t{{.State}}\t{{.Label "tortoise-ci-falkordb"}}\t{{.Label "tortoise-ci-postgres"}}' 2>/dev/null)"; rc=$?
    [ "$rc" = 0 ] || return 1
    : > "$out" 2>/dev/null || return 1
    [ -n "$list" ] || return 0
    rows="$(printf '%s\n' "$list" | awk -F'\t' 'NF { st = ($2 == "" ? "unknown" : $2); c = (($3 != "") || ($4 != "")) ? 1 : 0; printf "%s\t%s\t%s\n", $1, st, c }')"
    [ -n "$rows" ] || return 0
    errf="$out.err"
    while IFS=$'\t' read -r name state ci_flag; do
        [ -n "$name" ] || continue
        if [ "$CI_ONLY" = "1" ]; then
            pop="$(population "$name" "$ci_flag")"
            case "${pop%%$'\t'*}" in
                ci) : ;;
                *) printf '%s\t%s\t%s\t\n' "$name" "$state" "$ci_flag" >> "$out"; continue ;;
            esac
        fi
        # ⛔ STDERR GOES TO ITS OWN FILE, NEVER INTO THE VALUE (review round 2, P2). Two separate reasons:
        # (a) a container that VANISHED between `ps` and `inspect` (the lane's own `reap_orphans()` does
        #     exactly that) is a SKIP, not an unreadable age — writing it as an empty epoch now abstains
        #     and reds an entirely healthy box, the same "alarm that fires on success" this family exists
        #     to avoid; and (b) a SUCCESSFUL inspect can carry a docker warning on stderr (`Error loading
        #     config file: ~/.docker/config.json: permission denied` — a real shape when the unit's
        #     derived HOME differs from the account that created that file), and merging stderr into the
        #     value makes every tick unparseable → the pass would abstain forever on a healthy daemon.
        created="$(tb_timeout "$READ_TIMEOUT" "$DOCKER_BIN" inspect -f '{{.Created}}' "$name" 2>"$errf")"; prc=$?
        if [ "$prc" != 0 ] && grep -qiE 'no such (object|container)' "$errf" 2>/dev/null; then
            emit_line "GONE $name — no longer exists (removed between the list and its age read)"
            continue
        fi
        epoch=""
        if [ "$prc" = 0 ] && [ -n "$created" ]; then
            epoch="$(parse_iso_epoch "$created")"
            is_num "${epoch:-}" || epoch=""
        fi
        printf '%s\t%s\t%s\t%s\n' "$name" "$state" "$ci_flag" "$epoch" >> "$out"
    done <<< "$rows"
    rm -f "$errf" 2>/dev/null
    return 0
}

# ps_table <outfile> — "pid<TAB>ppid<TAB>etime<TAB>args" per process, NORMALISED to tabs. rc 1 when the
# read failed.
# ⛔ `ps -o pid=,ppid=,etime=,args=` is SPACE-separated, and args itself contains spaces, so the table must
# be normalised the same way lane-reap.sh's read_table does — peel the first three fields by regex — or a
# tab-splitting reader (`self_pids`, `clean_table`, `proof_no_process`) sees one field and never matches a
# pid. `etime=` rides along because the `ci` census needs a process AGE, and `etimes` (plain seconds) does
# not exist on macOS — `etime` is the portable spelling on both.
# ⛔ A HEADER-ONLY `ps` (a shim, or a host whose `-o name=` suppression is ignored) leaves `$out` EMPTY and
# that is rc 1: a table with no rows is a FAILED READ, never "no processes", and the caller aborts the
# whole pass on it.
# ⛔ THE PS CALL RUNS AS A DIRECT CHILD (redirection to a temp file, NO pipe, NO command substitution)
# so that the reader's own process is the ps child's parent: `self_pids` walks `$$`'s ancestry through
# this very table, and a command-substitution/piped ps would report the SUBSHELL as the reader's
# parent — the self-exclusion would then exclude the wrong pid and a witness would read its own
# reader as a live lane.
ps_table() {
    local out="$1" raw
    raw="$out.raw"
    tb_timeout "$READ_TIMEOUT" "$PS_BIN" -axo pid=,ppid=,etime=,args= > "$raw" 2>/dev/null || { rm -f "$raw"; return 1; }
    [ -s "$raw" ] || { rm -f "$raw"; return 1; }
    awk '
        {
            pid = $1; ppid = $2
            if (pid !~ /^[0-9]+$/ || ppid !~ /^[0-9]+$/) next
            cmd = $0
            sub(/^[ \t]*[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]*/, "", cmd)
            printf "%s\t%s\t%s\t%s\n", pid, ppid, $3, cmd
        }
    ' "$raw" > "$out"
    rm -f "$raw"
    [ -s "$out" ] || return 1
    return 0
}

# worktree_slugs <outfile> — "slug<TAB>path" per worktree of $REPO. rc 1 when the read FAILED or was
# not trustworthy.
# ⛔ PARTIAL IS A FAILURE, NOT A SMALLER LIST (#3372). The slug is the ownership proof: an empty or
# short list reads as "that worktree is gone" and licences the delete. So a SHA-1 that could not run, a
# slug that is not 10 lowercase hex chars, or a list that produced no rows FAILS the read — the caller
# then ABSTAINS for every `fdb-lane-*` instead of hiding a macOS TCC EPERM as `keep worktree-live`.
worktree_slugs() {
    local out="$1" raw rc line path slug src_rc
    raw="$(tb_timeout "$READ_TIMEOUT" "$GIT_BIN" -C "$REPO" worktree list --porcelain 2>/dev/null)"; rc=$?
    [ "$rc" = 0 ] && [ -n "$raw" ] || return 1
    : > "$out" 2>/dev/null || return 1
    while IFS= read -r line; do
        case "$line" in
            worktree\ *) path="${line#worktree }" ;;
            *) continue ;;
        esac
        [ -n "$path" ] || continue
        slug="$(printf '%s' "$path" | sha1_hex | cut -c1-10)"; src_rc=$?
        [ "$src_rc" = 0 ] || return 1
        case "$slug" in ''|*[!0-9a-f]*) return 1 ;; esac
        [ "${#slug}" -eq 10 ] || return 1
        printf '%s\t%s\n' "$slug" "$path" >> "$out"
    done <<< "$raw"
    [ -s "$out" ] || return 1
    return 0
}

# ── the reaper's OWN process tree, excluded from the process witness ───────────────────────────
# ⛔ LOAD-BEARING, not tidiness. The reaper's own command line — and, more importantly, the command
# line of the agent/controller that INVOKED it — can carry the container names and tokens under
# investigation (measured: an interactive agent running the reaper held every container name on its
# own argv, so the witness reported `live-process` for containers no lane process touched). Every
# probe the reaper forks (`docker inspect <name>`, `grep -e <name>`) carries them the same way. A
# witness that sees its own reader is measuring itself, so the reaper's ancestors AND descendants are
# excluded exactly as reap-lane-venvs.sh's `self_load` does. In production the invoker is a
# cron/systemd unit whose argv carries nothing, and the exclusion costs one table walk — it is the
# difference between a witness and a mirror.
self_pids() { # <pstable-file> <outfile> — one pid per line ($$, its ancestors, its descendants)
    local table="$1" out="$2" pid ppid depth=0 more
    : > "$out"
    printf '%s\n' "$$" >> "$out"
    [ -s "$table" ] || return 0
    # ancestors
    pid="$$"
    while [ -n "$pid" ] && [ "$pid" != "0" ] && [ "$depth" -lt 64 ]; do
        ppid="$(awk -F'\t' -v p="$pid" '$1 == p { print $2; exit }' "$table" 2>/dev/null)"
        [ -n "$ppid" ] && [ "$ppid" != "$pid" ] || break
        printf '%s\n' "$ppid" >> "$out"
        pid="$ppid"; depth=$((depth + 1))
    done
    # descendants (the reaper's probes/greps)
    more="$(awk -F'\t' -v root="$$" '
        { ppid[$1] = $2 }
        END {
            seen[root] = 1
            q[1] = root; n = 1
            for (i = 1; i <= n; i++) {
                p = q[i]
                for (c in ppid) if (ppid[c] == p && !(c in seen)) { seen[c] = 1; n++; q[n] = c; print c }
            }
        }' "$table" 2>/dev/null)"
    while IFS= read -r pid; do
        [ -n "$pid" ] && printf '%s\n' "$pid" >> "$out"
    done <<< "$more"
    return 0
}

# clean_table <raw> <selfpids> <outfile> — the ps table minus the reaper's own rows.
clean_table() {
    local raw="$1" self="$2" out="$3"
    awk -F'\t' 'NR==FNR { self[$1] = 1; next } !($1 in self) { print }' "$self" "$raw" > "$out" 2>/dev/null
    return 0
}

# ── classify ────────────────────────────────────────────────────────────────────────────────────
# Emits "<verdict>\t<reason>\t<name>" (verdict: reap | keep | abstain); empty for a non-candidate.
# `ci_flag`/`ci_census` are positional (8/9) rather than a second call: the label-based `ci` classification
# and the `Runner.Worker` census are both already known to the caller at the moment the row is judged.
classify() {
    local name="$1" created="$2" pstable="$3" wtfile="$4" snap="$5" wt_ok="${6:-0}" cstate="${7:-missing}"
    local ci_flag="${8:-0}" ci_census="${9:-}"
    local now kind token age verdict
    now="$(now_epoch)"
    if is_protected "$name"; then
        printf 'keep\tprotected-shared\t%s\n' "$name"; return 0
    fi
    kind="$(population "$name" "$ci_flag")"
    [ -n "$kind" ] || return 0
    token="${kind#*$'\t'}"; kind="${kind%%$'\t'*}"

    # ⛔ `--ci-only` JUDGES THE `ci` POPULATION AND NOTHING ELSE (agent-infra#4435). A standalone runner host
    # has no orchestrator snapshot and no checkout, so every other population would read as an abstention
    # ("cannot verify") — a permanent red on a healthy box. The keep is NAMED so an operator reading the
    # record can tell "not my business in this mode" from "the proof failed".
    if [ "$CI_ONLY" = "1" ] && [ "$kind" != "ci" ]; then
        printf 'keep\tci-only-mode\t%s\n' "$name"; return 0
    fi

    if ! is_num "$created"; then
        # ⛔ ABSTAIN, NOT KEEP (review P2). `keep` here made the pass exit 0 with `ok=1` while NO
        # container could be judged — the precise pre-#3372 macOS shape the issue is about, still
        # reachable for every class when no parser works. The verdict is safe either way (nothing is
        # removed); abstaining is what makes it LOUD: rc 3, `detail=`, and the unit's
        # `SuccessExitStatus=0 6` marks it failed instead of green.
        printf 'abstain\tunreadable-age\t%s\n' "$name"; return 0
    fi
    age=$(( now - created ))
    if ! proof_age "$created" "$now"; then
        printf 'keep\ttoo-recent\t%s\n' "$name"; return 0
    fi
    # OWNERSHIP first (the strongest proof; an unreadable record removes nothing).
    case "$kind" in
        worktree)
            if [ "$wt_ok" != "1" ]; then
                printf 'abstain\tworktree-list-unreadable\t%s\n' "$name"; return 0
            fi
            if ! proof_owner_gone_worktree "$token" "$wtfile"; then
                printf 'keep\tworktree-live\t%s\n' "$name"; return 0
            fi
            ;;
        ci)
            verdict="$(proof_ci_owner_gone "$created" "$ci_census")"
            case "$verdict" in
                pass) : ;;
                live)
                    printf 'keep\tci-worker-live\t%s\n' "$name"; return 0 ;;
                *)
                    # ⛔ ABSTAIN, NOT KEEP: an unreadable process age means the census could not answer, and
                    # "kept silently" is how a blind instrument licenses the leak it cannot see.
                    printf 'abstain\tci-worker-unreadable\t%s\n' "$name"; return 0 ;;
            esac
            ;;
        pr)
            case "$cstate" in
                failed)
                    printf 'abstain\tclaim-snapshot-failed\t%s\n' "$name"; return 0 ;;
                missing)
                    # Not a controller host: no snapshot to consult. KEEP (fail closed) without an
                    # abstention — `fdb-lane-*` does not depend on claims and still reaps cleanly.
                    printf 'keep\tclaim-snapshot-missing\t%s\n' "$name"; return 0 ;;
            esac
            if ! proof_no_claim "$token" "$snap"; then
                printf 'keep\tclaim-live\t%s\n' "$name"; return 0
            fi
            ;;
    esac
    # NO LIVE PROCESS (an unreadable table removes nothing).
    if ! proof_no_process "$name" "$token" "$pstable"; then
        printf 'keep\tlive-process\t%s\n' "$name"; return 0
    fi
    printf 'reap\towner-gone age=%ss no-process no-claim\t%s\n' "$age" "$name"
    return 0
}

# ── the state dir: a FULL DISK MUST NOT STOP THE PASS (#4361, same contract as disk-reaper's #2443) ──
state_dir_writable() { # <dir> — create it and PROVE a byte can be written
    local d="$1" p
    [ -n "$d" ] || return 1
    mkdir -p "$d" 2>/dev/null || return 1
    p="$d/.lane-container-reap-probe.$$"
    # Never write through a pre-planted name: a dangling symlink or FIFO is refused before the write.
    [ -e "$p" ] || [ -L "$p" ] && return 1
    ( set -C; printf 'x' >"$p" ) 2>/dev/null || { rm -f "$p" 2>/dev/null; return 1; }
    rm -f "$p" 2>/dev/null
    return 0
}

scratch_dir_writable() { # <dir> — create it and PROVE a scratch file can be written there
    state_dir_writable "$1"
}

ensure_scratch_dir() { # export TMPDIR to a writable scratch dir, preferring the caller's TMPDIR
    local cand seen=" "
    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        case "$seen" in *" $cand "*) continue ;; esac
        seen="$seen$cand "
        if scratch_dir_writable "$cand"; then
            export TMPDIR="$cand"
            return 0
        fi
    done <<<"$(printf '%s\n' "${TMPDIR:-/tmp}:$STATE_DIR/tmp:${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/pi-lane-container-reap}/tmp:${LANE_CONTAINER_TMPFS_ROOT:-/dev/shm}/tmp" | tr ':' '\n')"
    return 0
}

resolve_state_dir() {
    local cand seen=" " tried8 _ldir
    state_dir_writable "$STATE_DIR" && { ensure_scratch_dir; return 0; }
    while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        case "$seen" in *" $cand "*) continue ;; esac
        seen="$seen$cand "
        [ "$cand" = "$STATE_DIR" ] && continue
        # A pre-existing fallback must belong to this uid AND must not be a symlink (/dev/shm is 1777:
        # `-O` dereferences a symlink, so a planted link to any dir we own would otherwise be adopted as
        # this pass's state/lock/log dir and written into).
        [ -L "$cand" ] && continue
        if [ -e "$cand" ]; then
            [ -O "$cand" ] || continue
        fi
        state_dir_writable "$cand" || continue
        STATE_DIR_PRIMARY_NOTE="unwritable"
        STATE_DIR="$cand"
        if [ "$LOCK_ENV_SET" = 0 ]; then
            # The canonical lock is used when the tmpfs candidate itself is ours and writable; otherwise
            # the fallback state dir's own lock is the degraded, disclosed answer.
            if [ ! -L "$CANONICAL_LOCK_DIR" ] && mkdir -p "$CANONICAL_LOCK_DIR" 2>/dev/null \
               && [ ! -L "$CANONICAL_LOCK_DIR" ] && [ -O "$CANONICAL_LOCK_DIR" ] \
               && state_dir_writable "$CANONICAL_LOCK_DIR"; then
                LOCK_FILE="$CANONICAL_LOCK_DIR/lane-container-reap.lock"
            else
                LOCK_FILE="$STATE_DIR/lane-container-reap.lock"
                printf '%s: ⚠ the canonical lock dir %s is unusable too — this pass can only exclude against passes that resolved the same state dir\n' \
                    "$SCRIPT_NAME" "$CANONICAL_LOCK_DIR" >&2
            fi
        fi
        [ "$STATUS_ENV_SET" = 1 ] || STATUS_FILE="$STATE_DIR/lane-container-reap.status"
        [ "$LOG_ENV_SET" = 1 ] || LOG="$STATE_DIR/lane-container-reap.log"
        ensure_scratch_dir
        printf '%s: ⚠ state dir %s is unusable (unwritable) — running this pass on %s (lock, log, scratch, record)\n' \
            "$SCRIPT_NAME" "$STATE_DIR_PRIMARY" "$STATE_DIR" >&2
        return 0
    done <<<"$(printf '%s\n' "$STATE_DIR_FALLBACKS" | tr ':' '\n')"
    if [ -n "${STATE_DIR_FALLBACKS//:/}" ]; then
        tried8="$(printf '%s\n' "$STATE_DIR_FALLBACKS" | tr ':' '\n' | sed '/^$/d' | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
        printf '%s: cannot create state dir %s — and no fallback was writable (tried: %s)\n' \
            "$SCRIPT_NAME" "$STATE_DIR_PRIMARY" "$tried8" >&2
    else
        printf '%s: cannot create state dir %s — and no fallback is configured (LANE_CONTAINER_STATE_DIR_FALLBACKS is empty)\n' \
            "$SCRIPT_NAME" "$STATE_DIR_PRIMARY" >&2
    fi
    printf '%s: refusing to start — this pass would run with no lock and no readable record (exit 3).\n' "$SCRIPT_NAME" >&2
    exit 3
}

# ── the overlap lock ────────────────────────────────────────────────────────────────────────────
# WHY A LOCK AT ALL (#3372): the unit fires hourly and `RandomizedDelaySec`/`Persistent=true` can hand
# out two starts inside one window (a missed tick plus the next), and an operator can run `--apply` by
# hand. Two armed passes interleaving `docker rm -f` on the same name is not a corruption of the proofs —
# each removal re-reads them — but it doubles the docker load on a box the pass exists to UNLOAD, and the
# pass record would be written by whichever finished last.
#
# ⛔ THE PUBLISH IS `link(2)`, NOT `mkdir`, NOT `O_EXCL`-then-write. `link` fails ATOMICALLY with EEXIST
# on macOS APFS and on Linux ext4/overlayfs, and the lock file is complete the instant it becomes
# visible — so a second pass can never read a 0-byte newborn and call its holder malformed. `mkdir` would
# work too, but Ubuntu 26.04 ships uutils coreutils' `mkdir 0.10.0`, whose refusal text/errno the fleet
# has already been bitten by; `ln` has no such question.
_lock_publish() { # <tmpfile> <target> — 0 published, 1 target exists, 2 the filesystem refused us
    if ln "$1" "$2" 2>/dev/null; then return 0; fi
    # ⛔ THE DISCRIMINATION MATTERS: "lost a race" defers (rc 6); "cannot create files here" is a
    # BROKEN STATE and must FAIL CLOSED (rc 3), never be misreported as a benign deferral that prints
    # green forever on a box whose state dir is not writable.
    if [ -e "$2" ]; then return 1; fi
    return 2
}

_lock_write_tmp() { # <tmpfile> — 0 when a complete lock body was written
    local tmp="$1" d
    d="$(dirname "$tmp")"
    [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || return 1
    printf 'pid=%s\nepoch=%s\n' "$$" "$(now_epoch)" > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
    return 0
}

# _lock_stale <lockfile> — 0 when its holder is provably DEAD **and** the lock is older than the limit.
# Both halves are required: an invalid-but-fresh file may be a pass that is between `ln` and its own
# read, and a live pid is never stale whatever the clock says.
_lock_stale() {
    local f="$1" hp he now mtime
    hp="$(sed -n 's/^pid=//p' "$f" 2>/dev/null | head -n 1)"
    he="$(sed -n 's/^epoch=//p' "$f" 2>/dev/null | head -n 1)"
    now="$(now_epoch)"
    # ⛔ `kill -0 0` SIGNALS THE CALLER'S PROCESS GROUP — it must never be reached, so 0 is refused as a
    # pid before the probe. Same for empty/non-numeric (a truncated read).
    if is_num "${hp:-}" && [ "$((10#$hp))" -gt 0 ] && kill -0 "$((10#$hp))" 2>/dev/null; then
        return 1
    fi
    if is_num "${he:-}"; then
        [ "$((now - he))" -ge "$LOCK_STALE_LIMIT" ] && return 0
        return 1
    fi
    # Malformed/empty body: fall back to the filesystem's mtime, in wall-clock seconds. ⛔ NOT
    # `find -mmin`, whose `+0` means different things on GNU and BSD find.
    mtime="$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null)"
    is_num "${mtime:-}" || return 1
    [ "$((now - mtime))" -ge "$LOCK_STALE_LIMIT" ] && return 0
    return 1
}

# same_file <a> <b> — path identity for self-vs-peer exclusion (trailing slash / symlink safe).
same_file() {
    local a b
    a="$(printf '%s' "$1" | sed 's#/*$##')"
    b="$(printf '%s' "$2" | sed 's#/*$##')"
    [ -n "$a" ] && [ "$a" = "$b" ] && return 0
    [ -e "$1" ] && [ -e "$2" ] && [ "$1" -ef "$2" ]
}

# peer_lock_live <lockfile> — 0 when another live pass holds THAT lock. The same fail-closed rule as
# _lock_stale: a fresh tokenless/malformed file counts as LIVE (never treat an unreadable holder as
# absent); only a provably dead holder past LOCK_STALE_LIMIT is free.
peer_lock_live() {
    [ -n "$1" ] && [ -e "$1" ] || return 1
    _lock_stale "$1" && return 1
    return 0
}

# check_peer_locks — a fallback pass must not run beside a live healthy pass holding the configured
# dir's lock, and a healthy pass must not run beside a live fallback pass holding the canonical one.
# Called AFTER this pass acquired its own lock; returns 1 after releasing if a peer is live.
check_peer_locks() {
    local cand owner
    local primary_lock="$STATE_DIR_PRIMARY/lane-container-reap.lock"
    for cand in "$primary_lock" "$CANONICAL_LOCK_DIR/lane-container-reap.lock"; do
        [ -n "$cand" ] || continue
        if [ "$cand" = "$primary_lock" ] && [ -z "$STATE_DIR_PRIMARY_NOTE" ]; then
            continue
        fi
        if [ "$cand" = "$primary_lock" ] && [ "$LOCK_ENV_SET" = 1 ]; then
            continue
        fi
        if [ "$cand" = "$CANONICAL_LOCK_DIR/lane-container-reap.lock" ]; then
            [ ! -L "$CANONICAL_LOCK_DIR" ] && [ -O "$CANONICAL_LOCK_DIR" ] || continue
        fi
        same_file "$cand" "$LOCK_FILE" && continue
        peer_lock_live "$cand" || continue
        owner="$(sed -n 's/^pid=//p' "$cand" 2>/dev/null | head -n 1)"
        emit_line "deferred lock-held pid=${owner:-unknown} (must not run beside $cand)"
        log "cannot-verify peer-lock-live ($cand)"
        release_lock
        return 1
    done
    return 0
}

# _lock_take_stale <path> — remove a provably stale lock ATOMICALLY, or put it back and say no.
# ⛔ WHY NOT `rm -f` (review P2): `_lock_stale` is a VERDICT about a path and `rm` is an action on that
# path, so a pass that publishes a fresh lock between them has its LIVE lock deleted — after which two
# passes each believe they hold it, which is the one thing the lock exists to prevent. `mv` is atomic:
# whatever inode was at the path at rename time is what we get, so the re-judgement below is about the
# BYTES WE ACTUALLY TOOK. If they are a live holder's, they go back with `ln` (atomic, refuses to
# clobber a newer publication) and we defer. A missed verdict therefore costs one deferred tick, never
# a stolen lock.
_lock_take_stale() { # <path> -> 0 taken (path is free), 1 not stale / overtaken (lock restored)
    local path="$1" moved="$1.reaped.$$"
    [ -e "$path" ] || return 1
    _lock_stale "$path" || return 1
    mv -f "$path" "$moved" 2>/dev/null || return 1
    if _lock_stale "$moved"; then
        rm -f "$moved" 2>/dev/null
        return 0
    fi
    # Overtaken: the bytes we took are a LIVE holder's. Publish them back without clobbering, and keep
    # no copy of our own (a leftover `.reaped.$$` would be a second lock nobody reads).
    # ⛔ ONLY DISCARD OUR COPY ONCE THE PATH IS OCCUPIED AGAIN (review round 2, note): if the `ln` above
    # ever failed on a FREE path, deleting `$moved` would destroy the live holder's last link. This branch
    # is UNREACHABLE today — `.reclaim` serialises reclaimers, and the `_lock_stale` verdict above already
    # rejected a live holder before we ever `mv`'d — so the guard is DEFENSIVE, not pinned by an arm
    # (review round 3 measured that no arm reaches it; the claim that one did has been removed).
    ln "$moved" "$path" 2>/dev/null
    [ -e "$path" ] && rm -f "$moved" 2>/dev/null
    return 1
}

# _reclaim_acquire <tmpfile> — serialize stale-lock reclamation behind $LOCK_FILE.reclaim.
_reclaim_acquire() {
    local tmp="$1" rtmp="$LOCK_FILE.reclaim.tmp.$$"
    _lock_write_tmp "$rtmp" || { rm -f "$rtmp" 2>/dev/null; return 1; }
    if _lock_publish "$rtmp" "$LOCK_FILE.reclaim"; then
        RECLAIM_LOCK_HELD=1; rm -f "$rtmp" 2>/dev/null || true; return 0
    fi
    # A reclaim lock left by a killed pass is itself reclaimed, once, on the same dead-pid+age rule —
    # atomically, so a `.reclaim` published in between is restored rather than deleted.
    if _lock_take_stale "$LOCK_FILE.reclaim"; then
        if _lock_publish "$rtmp" "$LOCK_FILE.reclaim"; then
            RECLAIM_LOCK_HELD=1; rm -f "$rtmp" 2>/dev/null || true; return 0
        fi
    fi
    rm -f "$rtmp" 2>/dev/null || true
    return 1
}

# acquire_lock — 0 held, 3 the lock could not be CREATED (fail closed), 6 another pass holds it.
acquire_lock() {
    local tmp="$LOCK_FILE.tmp.$$" st holder_pid
    if ! _lock_write_tmp "$tmp"; then return 3; fi
    _lock_publish "$tmp" "$LOCK_FILE"; st=$?
    if [ "$st" = 0 ]; then
        LOCK_HELD=1
        rm -f "$tmp" 2>/dev/null || true
        return 0
    fi
    if [ "$st" = 2 ]; then
        rm -f "$tmp" 2>/dev/null || true
        return 3
    fi
    if ! _reclaim_acquire "$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        LOCK_HOLDER="$(sed -n 's/^pid=//p' "$LOCK_FILE" 2>/dev/null | head -n 1)"
        return 6
    fi
    # We hold .reclaim: RE-READ the lock. The holder may have released it while we waited, and the
    # stale check must be about the file we are about to remove, not the one we first saw.
    if [ ! -e "$LOCK_FILE" ]; then
        if _lock_publish "$tmp" "$LOCK_FILE"; then
            LOCK_HELD=1; rm -f "$tmp" 2>/dev/null || true; rm -f "$LOCK_FILE.reclaim" 2>/dev/null; RECLAIM_LOCK_HELD=0
            return 0
        fi
    fi
    if _lock_take_stale "$LOCK_FILE"; then
        if _lock_publish "$tmp" "$LOCK_FILE"; then
            # ⛔ AND THE LOCK WE NOW HOLD MUST NAME US (review P2). `link(2)` guarantees it, but the
            # check is what makes the guarantee LOCAL to this function instead of an assumption a future
            # edit to the publish path can break silently — the cost is one `sed`, and the failure it
            # prevents is two passes reaping at once.
            if [ "$(sed -n 's/^pid=//p' "$LOCK_FILE" 2>/dev/null | head -n 1)" = "$$" ]; then
                LOCK_HELD=1; rm -f "$tmp" 2>/dev/null || true; rm -f "$LOCK_FILE.reclaim" 2>/dev/null; RECLAIM_LOCK_HELD=0
                return 0
            fi
        fi
    fi
    LOCK_HOLDER="$(sed -n 's/^pid=//p' "$LOCK_FILE" 2>/dev/null | head -n 1)"
    rm -f "$tmp" 2>/dev/null || true
    rm -f "$LOCK_FILE.reclaim" 2>/dev/null || true; RECLAIM_LOCK_HELD=0
    return 6
}

# release_lock — ownership-checked: a pass removes the shared lock only when the pid it names is ITS own.
release_lock() {
    local hp
    if [ "$RECLAIM_LOCK_HELD" = "1" ]; then rm -f "$LOCK_FILE.reclaim" 2>/dev/null || true; RECLAIM_LOCK_HELD=0; fi
    if [ "$LOCK_HELD" = "1" ]; then
        hp="$(sed -n 's/^pid=//p' "$LOCK_FILE" 2>/dev/null | head -n 1)"
        if [ "${hp:-}" = "$$" ]; then rm -f "$LOCK_FILE" 2>/dev/null || true; fi
        LOCK_HELD=0
    fi
    rm -f "$LOCK_FILE.tmp.$$" "$LOCK_FILE.reclaim.tmp.$$" 2>/dev/null || true
    return 0
}

# cleanup_and_exit <rc> — the TERM/INT path. Exit codes match the shell's own convention (143/130) so a
# killed pass is distinguishable from one that returned 3 because a read failed.
cleanup_and_exit() {
    local rc="$1"
    release_lock
    [ -n "$SCRATCH" ] && rm -f $SCRATCH 2>/dev/null
    command -v tb_watchdogs_reap >/dev/null 2>&1 && tb_watchdogs_reap
    command -v tb_bound_cleanup >/dev/null 2>&1 && tb_bound_cleanup
    exit "$rc"
}

# ── removal (re-reads every proof immediately before `docker rm -f`) ────────────────────────────
remove_one() {
    local name="$1" created raw self pstable wtfile snap row kind token wt_ok=0 cstate ccreated cinspect irc cierr cci ci_census verdict rest reason cname
    # ⛔ STDERR IS CAPTURED BECAUSE "GONE" AND "UNREADABLE" ARE OPPOSITE FACTS (review P2). The lane's own
    # `reap_orphans()` can remove the container inside this window, and the old shape recorded that as a
    # fail-closed abstention: rc 3 and a fleet-health alarm reading "nothing reaped" over the pass
    # SUCCEEDING. An alarm that fires on success is how the next real one gets ignored.
    # ⛔ THE VALUE IS STDOUT ONLY (review round 2, P2). Merging stderr in made a SUCCESSFUL inspect that
    # warned (`Error loading config file: ~/.docker/config.json: permission denied`) unparseable, so the
    # pass would abstain — and remove nothing — on every tick, forever, on a healthy daemon. The stderr
    # file exists solely to tell "GONE" from "unreadable".
    # ⛔ ONE INSPECT ANSWERS BOTH QUESTIONS, AND IT MUST BE NIL-SAFE (agent-infra#4435): the re-check needs
    # the container's age AND whether it carries a `ci` label, and two separate `docker inspect` calls would
    # let the container be re-created between them. `{{if .Config}}` chains guard a container whose config is
    # absent, and the `|` delimiter (never a TAB — the value is read back through a tab-split table
    # elsewhere) keeps the two fields separable by `awk -F'|'`.
    cierr="$(mktemp "${TMPDIR:-/tmp}/lce.XXXXXX")"
    SCRATCH="$SCRATCH $cierr"
    cinspect="$(tb_timeout "$READ_TIMEOUT" "$DOCKER_BIN" inspect -f '{{.Created}}|{{if .Config}}{{if .Config.Labels}}{{if index .Config.Labels "tortoise-ci-falkordb"}}1{{else if index .Config.Labels "tortoise-ci-postgres"}}1{{else}}0{{end}}{{else}}0{{end}}{{else}}0{{end}}' "$name" 2>"$cierr")"; irc=$?
    if [ "$irc" != 0 ]; then
        if grep -qiE 'no such (object|container)' "$cierr" 2>/dev/null; then
            rm -f "$cierr" 2>/dev/null
            emit_line "GONE $name — no longer exists (removed by its lane between the list and the re-check); nothing to remove"
            return 0
        fi
        # ⛔ ANY OTHER FAILURE IS NOT A PERMISSION TO DELETE. The old shape fell through with `ci_flag=0`
        # and judged the container on a read that never happened; abstaining is what makes it loud.
        rm -f "$cierr" 2>/dev/null
        emit_line "KEEP $name — unreadable inspect at removal; NOT removed"
        ABSTAINED=$((ABSTAINED + 1))
        return 0
    fi
    rm -f "$cierr" 2>/dev/null
    ccreated="$(printf '%s' "$cinspect" | awk -F'|' '{ if (NF < 2) { print $0 } else { print $1 } }')"
    cci="$(printf '%s' "$cinspect" | awk -F'|' '{ if (NF < 2) { print "0" } else { print $2 } }')"
    created="$(parse_iso_epoch "${ccreated:-}")"
    is_num "${created:-}" || { emit_line "KEEP $name — unreadable age at removal; NOT removed"; ABSTAINED=$((ABSTAINED + 1)); return 0; }
    kind="$(population "$name" "$cci")"; token="${kind#*$'\t'}"; kind="${kind%%$'\t'*}"
    [ -n "$kind" ] || { emit_line "KEEP $name — no longer a managed name at removal; NOT removed"; ABSTAINED=$((ABSTAINED + 1)); return 0; }
    raw="$(mktemp "${TMPDIR:-/tmp}/lcr.XXXXXX")"
    self="$(mktemp "${TMPDIR:-/tmp}/lcs.XXXXXX")"
    pstable="$(mktemp "${TMPDIR:-/tmp}/lcp.XXXXXX")"
    wtfile="$(mktemp "${TMPDIR:-/tmp}/lcw.XXXXXX")"
    snap="$(mktemp "${TMPDIR:-/tmp}/lcg.XXXXXX")"
    SCRATCH="$SCRATCH $raw $self $pstable $wtfile $snap"
    # ⛔ A BLIND RE-READ MUST REFUSE THE REMOVAL, not merely fall through to an empty witness: an
    # empty cleaned table reads as "no process", so a ps that failed at the moment of removal would
    # otherwise license the delete.
    if ! ps_table "$raw"; then
        emit_line "KEEP $name — ps unreadable at removal; NOT removed"
        rm -f "$raw" "$self" "$pstable" "$wtfile" "$snap"
        ABSTAINED=$((ABSTAINED + 1))
        return 0
    fi
    # ⛔ THE CENSUS RUNS ON THE **RAW** TABLE (agent-infra#4435): inside a CI job the reaper's own ancestor
    # IS a `Runner.Worker`, and the cleaned table would have excluded it.
    ci_census="$(ci_worker_census "$raw" "$(now_epoch)")"
    self_pids "$raw" "$self"
    clean_table "$raw" "$self" "$pstable"
    if [ "$CI_ONLY" = "1" ]; then
        wt_ok=0; cstate="missing"; : > "$wtfile"
    else
        if worktree_slugs "$wtfile" 2>/dev/null && [ -s "$wtfile" ]; then wt_ok=1; else wt_ok=0; : > "$wtfile"; fi
        cstate="$(claim_snapshot_read "$snap")"
        cstate="$(claim_snapshot_state "$snap" "$cstate")"
    fi
    row="$(classify "$name" "$created" "$pstable" "$wtfile" "$snap" "$wt_ok" "$cstate" "$cci" "$ci_census")"
    rm -f "$raw" "$self" "$pstable" "$wtfile" "$snap"
    case "$row" in
        reap*)
            if tb_timeout "$READ_TIMEOUT" "$DOCKER_BIN" rm -f "$name" >/dev/null 2>&1; then
                emit_line "REMOVED $name"
                REMOVED=$((REMOVED + 1))
            else
                emit_line "FAILED $name — docker rm -f refused; NOT removed"
                FAILED=$((FAILED + 1))
            fi
            ;;
        abstain*|keep*)
            verdict="${row%%$'\t'*}"; rest="${row#*$'\t'}"; reason="${rest%%$'\t'*}"; cname="${rest#*$'\t'}"
            if [ "$verdict" = "abstain" ]; then
                ABSTAINED=$((ABSTAINED + 1))
            else
                KEPT=$((KEPT + 1))
            fi
            emit_line "KEEP ${cname:-$name} — $reason (re-check refused)"
            ;;
        *)
            emit_line "KEEP $name — could not re-classify at removal; NOT removed"
            ABSTAINED=$((ABSTAINED + 1))
            ;;
    esac
    return 0
}

# ── main pass ───────────────────────────────────────────────────────────────────────────────────
main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --apply) DRY_RUN=0; APPLY=1 ;;
            --dry-run) DRY_RUN=1; APPLY=0 ;;
            --repo) REPO="${2:-}"; REPO_CANDIDATES=""; REPO_FLAG_GIVEN=1; shift ;;
            --min-age) MIN_AGE="${2:-$MIN_AGE}"; shift ;;
            --ci-only) CI_ONLY=1 ;;
            --json) JSON=1 ;;
            -h|--help) usage; return 0 ;;
            *) printf '%s: unknown argument %s\n' "$SCRIPT_NAME" "$1" >&2; return 2 ;;
        esac
        shift
    done
    is_num "$MIN_AGE" || { printf '%s: --min-age must be a positive integer\n' "$SCRIPT_NAME" >&2; return 2; }
    case "$CI_ONLY" in
        0|1) : ;;
        *) printf '%s: LANE_CONTAINER_CI_ONLY must be 0 or 1 (got %s)\n' "$SCRIPT_NAME" "$CI_ONLY" >&2; return 2 ;;
    esac
    # ⛔ `--ci-only` AND `--repo` ARE MUTUALLY EXCLUSIVE (agent-infra#4435). The mode exists precisely for a
    # host with NO checkout; accepting a repo in it would be an invocation whose declared intent and its
    # mode disagree, and whichever won silently would be the wrong answer. Refused, not reconciled.
    if [ "$CI_ONLY" = "1" ] && [ "$REPO_FLAG_GIVEN" = "1" ]; then
        printf '%s: --ci-only and --repo are mutually exclusive — --ci-only judges only the CI container population and never reads a checkout\n' "$SCRIPT_NAME" >&2
        return 2
    fi
    # ⛔ AND AN AMBIENT `LANE_CONTAINER_REPO`/`$REPO` MUST NOT TRIP THAT REFUSAL: a standalone runner's
    # keys.env may carry either, and neither is a DECLARED repo for this invocation.
    [ "$CI_ONLY" = "1" ] && { REPO=""; REPO_CANDIDATES=""; }
    # ⛔ ONE DECLARATION, VALIDATED HERE rather than defaulted silently: an unusable margin would make the
    # causality comparison arithmetic on garbage, and bash errors there are FALSE tests (fail OPEN).
    is_num "$REAP_CI_CLOCK_MARGIN_S" || { printf '%s: REAP_CI_CLOCK_MARGIN_S must be a non-negative integer (got %s)\n' "$SCRIPT_NAME" "$REAP_CI_CLOCK_MARGIN_S" >&2; return 2; }
    [ "$DRY" = "0" ] && { DRY_RUN=0; APPLY=1; }

    # ── the state dir / lock / scratch: a full `/` must not stop the pass (#4361) ────────────────
    resolve_state_dir

    # ── REPO: the box's value, through the ONE resolver (`repo-slug.sh`) ──────────────────────────
    # Located beside this script first (a checkout), then flat ($O, and the farm at
    # ~/.pi/agent/scripts) — an entry counts only if it actually DEFINES `resolve_repo`, so a stale
    # copy cannot shadow a good one and leave the consolidation silently inert.
    # ⛔ AN EXPLICIT `LANE_CONTAINER_REPO_SLUG_LIB` IS AUTHORITATIVE AND FAIL-CLOSED: if it is pinned and
    # unusable, the pass REFUSES (rc 3) rather than sliding to a different copy of the resolver — a
    # pinned path that silently resolves elsewhere is how "the operator pinned it" and "the pass used it"
    # come apart.
    _rsl_pin="${LANE_CONTAINER_REPO_SLUG_LIB:-}"
    if [ "$CI_ONLY" = "1" ]; then
        # ⛔ NO RESOLVER, NO REPO, NO CANDIDATES (agent-infra#4435). A standalone runner host has no
        # orchestrator checkout, and sourcing the resolver only to refuse its output is the #1974 shape one
        # layer over. The mode is strictly explicit, so this branch can only be reached by an invocation
        # that said `--ci-only` — the bare invocation still runs the resolver and still refuses.
        :
    elif [ -n "$_rsl_pin" ]; then
        if [ ! -r "$_rsl_pin" ]; then
            printf '%s: LANE_CONTAINER_REPO_SLUG_LIB=%s is not readable — refusing rather than resolving the repo with a different copy\n' "$SCRIPT_NAME" "$_rsl_pin" >&2
            return 3
        fi
        # shellcheck disable=SC1090
        . "$_rsl_pin" 2>/dev/null || return 3
    else
        for _rsl in "$SELF_DIR/repo-slug.sh" "$SELF_DIR/orchestrator-harness/repo-slug.sh" \
                    "${HOME:-}/.pi/agent/scripts/repo-slug.sh" \
                    "${AGENT_INFRA_PATH:-}/scripts/orchestrator-harness/repo-slug.sh"; do
            [ -n "$_rsl" ] && [ -f "$_rsl" ] || continue
            # shellcheck disable=SC1090
            . "$_rsl" 2>/dev/null || continue
            command -v resolve_repo >/dev/null 2>&1 && break
            unset -f resolve_repo 2>/dev/null || true
        done
    fi
    if [ "$CI_ONLY" = "1" ]; then
        :
    elif command -v resolve_repo >/dev/null 2>&1; then
        REPO="$(resolve_repo)" || return $?
    elif [ -z "$REPO" ]; then
        printf '%s: REPO is unset and repo-slug.sh (the ONE resolver) was not found beside this script (%s) or in $AGENT_INFRA_PATH — pass --repo <checkout>\n' "$SCRIPT_NAME" "$SELF_DIR" >&2
        return 2
    fi

    # ── the overlap lock, before ANY probing or writing ───────────────────────────────────────────
    local lrc=0
    acquire_lock || lrc=$?
    case "$lrc" in
        0) ;;
        6) emit_line "deferred lock-held pid=${LOCK_HOLDER:-unknown}"; return 6 ;;
        *) log "cannot-verify lock-unwritable ($LOCK_FILE)"
           printf '%s: CANNOT-VERIFY — the overlap lock %s could not be created; nothing was judged\n' "$SCRIPT_NAME" "$LOCK_FILE"
           return 3 ;;
    esac
    # A live pass holding the OTHER lock (configured-dir vs canonical tmpfs) must defer this one.
    if ! check_peer_locks; then return 6; fi
    # Only the lock holder registers the cleanup traps: before the lock there is nothing of ours to
    # release, and an EXIT trap that ran in a DEFERRED pass would remove the holder's lock.
    trap 'cleanup_and_exit 143' TERM
    trap 'cleanup_and_exit 130' INT
    trap 'release_lock; command -v tb_watchdogs_reap >/dev/null 2>&1 && tb_watchdogs_reap; command -v tb_bound_cleanup >/dev/null 2>&1 && tb_bound_cleanup; if [ -n "$SCRATCH" ]; then rm -f $SCRATCH 2>/dev/null; fi' EXIT

    # ── bounded execution (scripts/lib/bounded.sh) ──────────────────────────────────────────────
    # ⛔ SOURCED HERE, AFTER THE LOCK: `write_status 3 … bounded-lib-missing` must be strictly
    # lock-holder-only, like every other record this pass writes.
    local bounded_path=""
    if [ -n "${BOUNDED_LIB:-}" ]; then
        [ -r "$BOUNDED_LIB" ] && bounded_path="$BOUNDED_LIB"
    else
        for _bl in "$SELF_DIR/lib/bounded.sh" "$SELF_DIR/../lib/bounded.sh" \
                   "${HOME:-}/.pi/agent/scripts/lib/bounded.sh" \
                   "${AGENT_INFRA_PATH:-}/scripts/lib/bounded.sh"; do
            [ -n "$_bl" ] && [ -r "$_bl" ] && { bounded_path="$_bl"; break; }
        done
    fi
    if [ -z "$bounded_path" ]; then
        printf '%s: CANNOT-VERIFY — scripts/lib/bounded.sh was not found (BOUNDED_LIB=%s); nothing was judged\n' "$SCRIPT_NAME" "${BOUNDED_LIB:-unset}"
        log "cannot-verify bounded-lib-missing"
        write_status 3 0 0 bounded-lib-missing
        release_lock
        return 3
    fi
    # ⛔ AN EXPLICIT `LANE_CONTAINER_TIMEOUT_BIN` BECOMES bounded.sh's OWN PIN, so its authority rule
    # applies: an unusable pin is NAMED (TB_TIMEOUT_KIND=invalid -> refuse), never replaced.
    if [ -n "$TIMEOUT_BIN_SET" ]; then export TB_TIMEOUT_BIN="$TIMEOUT_BIN"; fi
    # shellcheck disable=SC1090
    . "$bounded_path" 2>/dev/null || bounded_path=""
    if [ -z "$bounded_path" ] || [ "${TB_TIMEOUT_KIND:-}" = "invalid" ] || ! command -v tb_timeout >/dev/null 2>&1; then
        printf '%s: CANNOT-VERIFY — %s could not bound this pass (TB_TIMEOUT_KIND=%s); nothing was judged\n' "$SCRIPT_NAME" "${BOUNDED_LIB:-$bounded_path}" "${TB_TIMEOUT_KIND:-unset}"
        log "cannot-verify bounded-lib-missing"
        write_status 3 0 0 bounded-lib-missing
        release_lock
        return 3
    fi
    # ⛔ ONE SCRATCH DIR FOR THE WHOLE PASS WHEN THE WATCHDOG IS INTERNAL, created in the PARENT: every
    # `$(…)` probe below is a subshell, so a lazily-created dir inside one would be cleaned (or leaked)
    # per probe — and a Mac has no GNU timeout, so the internal watchdog is the NORMAL path there.
    [ "${TB_TIMEOUT_KIND:-}" = "internal" ] && { tb_bound_tmp || true; }

    local dlist raw self pstable wtfile snap wt_ok=0 cstate wrc
    dlist="$(mktemp "${TMPDIR:-/tmp}/lcd.XXXXXX")"
    raw="$(mktemp "${TMPDIR:-/tmp}/lcr.XXXXXX")"
    self="$(mktemp "${TMPDIR:-/tmp}/lcs.XXXXXX")"
    pstable="$(mktemp "${TMPDIR:-/tmp}/lcp.XXXXXX")"
    wtfile="$(mktemp "${TMPDIR:-/tmp}/lcw.XXXXXX")"
    snap="$(mktemp "${TMPDIR:-/tmp}/lcg.XXXXXX")"
    # ⛔ THE PER-PROBE STDERR FILES ARE REGISTERED TOO (review round 3): a pass killed mid-loop must not
    # leave `lcd.<rand>.err` behind while the trap removes its siblings — one file per TimeoutStartSec
    # kill, on an hourly clock.
    SCRATCH="$SCRATCH $dlist $dlist.err $raw $self $pstable $wtfile $snap"

    if ! docker_list "$dlist"; then
        printf '%s: CANNOT-VERIFY — docker ps could not be read; nothing was judged\n' "$SCRIPT_NAME"
        log "cannot-verify docker-unreadable"
        write_status 3 0 0 docker-unreadable
        release_lock
        return 3
    fi
    # ⛔ A BLIND `ps` MUST ABORT THE WHOLE PASS, not merely keep every container: "kept" over a
    # population it could not see would read as "the reaper found nothing reapable", which is exactly
    # how a blind instrument licenses the leak it cannot see.
    if ! ps_table "$raw"; then
        printf '%s: CANNOT-VERIFY — ps could not be read; nothing was judged\n' "$SCRIPT_NAME"
        log "cannot-verify ps-unreadable"
        write_status 3 0 0 ps-unreadable
        release_lock
        return 3
    fi
    # ⛔ THE CENSUS IS COMPUTED ONCE PER PASS FROM THE **RAW** TABLE (agent-infra#4435): `self_pids` drops
    # the reaper's own ancestors, and inside a CI job the ancestor IS a `Runner.Worker` — the cleaned table
    # would answer "no worker" and certify every container on the host.
    local ci_census
    ci_census="$(ci_worker_census "$raw" "$(now_epoch)")"
    self_pids "$raw" "$self"
    clean_table "$raw" "$self" "$pstable"
    if [ "$CI_ONLY" = "1" ]; then
        # No checkout and no claim snapshot to consult: the `ci` population is proved against worker
        # liveness + age alone, and every other population is kept by name before any age test.
        wt_ok=0; cstate="missing"; : > "$wtfile"
    else
        if worktree_slugs "$wtfile" 2>/dev/null && [ -s "$wtfile" ]; then wt_ok=1; else wt_ok=0; : > "$wtfile"; fi
        cstate="$(claim_snapshot_read "$snap")"
        cstate="$(claim_snapshot_state "$snap" "$cstate")"
    fi

    local name state ci_flag created row candidates=0 verdict rest reason cname abstain_detail=""
    while IFS=$'\t' read -r name state ci_flag created; do
        [ -n "$name" ] || continue
        row="$(classify "$name" "$created" "$pstable" "$wtfile" "$snap" "$wt_ok" "$cstate" "$ci_flag" "$ci_census")"
        [ -n "$row" ] || continue
        candidates=$((candidates + 1))
        verdict="${row%%$'\t'*}"; rest="${row#*$'\t'}"; reason="${rest%%$'\t'*}"; cname="${rest#*$'\t'}"
        case "$verdict" in
            reap)
                if [ "$DRY_RUN" = "1" ]; then
                    emit_line "WOULD-REMOVE $cname — $reason"
                else
                    remove_one "$cname"
                fi
                ;;
            keep)
                KEPT=$((KEPT + 1)); emit_line "KEEP $cname — $reason" ;;
            abstain)
                ABSTAINED=$((ABSTAINED + 1))
                [ -n "$abstain_detail" ] || abstain_detail="$reason"
                emit_line "KEEP $cname — $reason (abstained: never reap on uncertainty)" ;;
        esac
    done < "$dlist"

    rm -f "$dlist" "$raw" "$self" "$pstable" "$wtfile" "$snap"

    if [ "$JSON" = "1" ]; then
        printf '{"candidates":%d,"removed":%d,"kept":%d,"abstained":%d,"failed":%d,"mode":"%s"}\n' \
            "$candidates" "$REMOVED" "$KEPT" "$ABSTAINED" "$FAILED" "$([ "$APPLY" = "1" ] && echo apply || echo dry-run)"
    else
        printf '%s: candidates=%d removed=%d kept=%d abstained=%d failed=%d mode=%s\n' \
            "$SCRIPT_NAME" "$candidates" "$REMOVED" "$KEPT" "$ABSTAINED" "$FAILED" \
            "$([ "$APPLY" = "1" ] && echo apply || echo dry-run)"
    fi
    log "pass candidates=$candidates removed=$REMOVED kept=$KEPT abstained=$ABSTAINED failed=$FAILED mode=$([ "$APPLY" = "1" ] && echo apply || echo dry-run)"
    trim_log

    # The verdict is computed ONCE, recorded, and returned — so the record and the exit status can
    # never disagree (a record that says ok beside a non-zero exit is the false PASS shape).
    wrc=0
    [ "$ABSTAINED" -gt 0 ] && wrc=3
    [ "$FAILED" -gt 0 ] && wrc=4
    case "$wrc" in
        0) write_status 0 1 "$candidates" ok ;;
        3) write_status 3 0 "$candidates" "${abstain_detail:-abstained}" ;;
        *) write_status 4 0 "$candidates" removal-failed ;;
    esac
    release_lock
    return "$wrc"
}

main "$@"
