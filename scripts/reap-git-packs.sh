#!/usr/bin/env bash
# reap-git-packs.sh — compact `.git/objects/pack` and clear orphaned `tmp_*` object scratch
# (class=git-pack, agent-infra#4451).
#
# THE MEASURED DEFECT (2026-11-25, five cloud cells). A partial clone carries
# `remote.origin.promisor=true`, `remote.origin.partialclonefilter=blob:none` and — on every one of
# these checkouts — `gc.auto=0`, so NOTHING ever consolidates its object store:
#
#   pi-cell-5  /home/cmux/tortoise/.git/objects/pack   58 GB   22,147 packs   22,145 `.promisor`
#   pi-cell-3  same sink                               37 GB
#   pi-cell-1  same sink                               34 GB
#   pi-cell-2/-4                                       1.7–1.8 GB   (the healthy shape)
#
# plus hundreds of crashed `tmp_pack_*` / `tmp_obj_*` scratch files from killed fetches. `git gc`
# on pi-cell-3 failed outright (`rc=128`) on a stale 0-byte ref lock (`refs/heads/p1-10360b.lock`),
# so the one command a human reaches for did not even run.
#
# ⛔ WHY THIS IS A PIPELINE DEFECT AND NOT TIDINESS. `.git/objects/pack` matched NONE of the entry
# point's six classes: not a package cache (`uv`), not a lane env (`venv`), not a tracked checkout
# (`worktree`), not a surplus install (`duplicate-install`), not a runner `_work` (`runner-work`),
# not a runner package cache (`runner-cache`). So 34–58 GB sat in no traffic class while the hourly
# pass reported healthy — a sink with no class is a sink nothing measures. A compaction pass took
# one cell from 58 GB to under 3 GB with no work lost: the objects stay, the PACKS around them go.
#
# ── WHAT THIS OWNS, AND WHAT IT NEVER TOUCHES ─────────────────────────────────────────────────────
# Two phases, both under one per-repo lock and one process-census gate:
#
#   Phase A — AGED ORPHANED SCRATCH. `tmp_pack_*` / `tmp_idx_*` / `tmp_rev_*` directly under
#             `<git-common-dir>/objects/pack`, and `tmp_obj_*` up to two levels under
#             `<git-common-dir>/objects`, older than `REAP_GP_TMP_MIN_AGE_MINUTES` (default 120).
#             These are the staged-then-abandoned outputs of `git index-pack` / `git fetch`; git
#             removes its own on success, so a file that survived the bound belongs to a writer
#             that was killed. ⛔ A FRESH one is a LIVE writer's file and is never a candidate —
#             that is the whole reason the bound exists rather than "anything named tmp_".
#
#   Phase B — CRUFT-SAFE REPACK, gated by size/count AND by free-space headroom. Only when the pack
#             directory exceeds `REAP_GP_MAX_PACKS` (50) or `REAP_GP_MAX_PACK_MB` (4096), and only
#             when the filesystem holding it has at least `REAP_GP_MIN_FREE_MB` (4096) free. The
#             repack is `--cruft` where git supports it, so UNREACHABLE OBJECTS are packed with an
#             mtime and kept for `--cruft-expiration=2.weeks.ago` instead of being discarded, and
#             concurrent fetches/commits are safe by construction.
#
# ⛔ NEVER `git gc`. NEVER `git worktree prune`. NEVER `git reflog expire`. `AGENTS.md` forbids all
# three in an unattended pass (`git gc` runs `worktree prune` itself and must not touch a live
# lane's checkouts), and the pi-cell-3 measurement shows `gc` failing permanently on a stale ref
# lock that this class must not care about. A `repack` touches the object store only.
#
# ⛔ AND IT NEVER UN-PARTIALIZES A REPO. No network, no `--refetch`, no fetch at all: the existing
# packs are consolidated locally. `.promisor` packs are preserved as promisor packs, so the repo
# keeps its `blob:none` behaviour exactly as the operator configured it (verified by the suite with
# origin unreachable: `git fsck --strict` stays clean afterwards).
#
# ── THE SAFETY GATES, AND WHY EACH ONE EXISTS ─────────────────────────────────────────────────────
# 1. THE WRITER CENSUS IS FAIL-CLOSED, AND IT IS ASKED BEFORE ANYTHING IS REMOVED OR REPACKED.
#    A `ps` that cannot answer is NOT "no git is running" — it is "I do not know", so the pass exits
#    3 having removed nothing (`census=unreadable`). Measured shape this closes: the same class of
#    defect `reap-lane-venvs.sh` records for a missing probe, and `reap-runner-cache.sh` for an
#    unreadable process table.
#    ⛔ THE MATCH IS ANCHORED TO GIT INVOCATIONS, NOT TO SUBSTRINGS. A bare `gc`/`prune` substring
#    test false-defers on `gcc`, `gcloud`, `uv cache prune` and `pi-task-session-prune.sh` — the
#    class would then be INERT ON EVERY BOX THAT BUILDS ANYTHING, while reporting `deferred` and
#    looking healthy. Two anchored shapes cover both spellings of a git sub-command:
#      · `/git-(index-pack|pack-objects|repack|gc|…)`   the dashed builtin form
#      · `/git (… )gc`                                  `git`, any leading options, then the builtin
# 2. THE DEFERRAL IS CONDITIONAL ON THERE BEING WORK. A healthy repo (under both thresholds, no aged
#    scratch) returns 0 even while an unrelated `git fetch` is running somewhere — a class that
#    defers whenever the fleet is busy is a class that never runs, which is the inert-enforcer shape
#    this whole feature exists to remove. `exit 7` (deferred) is emitted only when a repo that HAS
#    work sees a live git writer.
# 3. THE HEADROOM GATE IS ASKED AFTER PHASE A AND BEFORE THE REPACK. `git repack` writes a new pack
#    beside the old ones before deleting them, so on a box with 2 GB free it turns a bad situation
#    into an ENOSPC death spiral and leaves the multi-GB `tmp_pack_*` behind. Below
#    `REAP_GP_MIN_FREE_MB` the repack is REFUSED (`REFUSED-HEADROOM`, exit 3) — but Phase A still
#    ran first, because reclaiming scratch is exactly what creates the headroom.
# 4. THE LOCK IS A PORTABLE `mkdir`, KEYED ON THE CANONICAL `<git-common-dir>`. Two repos that share
#    an object store (a checkout and its linked worktrees) canonicalise to ONE key, so they cannot
#    be scanned or repacked twice, and the lock is mutually exclusive across simultaneous passes.
#    `flock` is absent on macOS and GNU `stat -c` is not portable, so the token is plain text
#    (`pid=`, `started=`) inside the acquired directory. A tokenless lock — a pass SIGKILLed between
#    `mkdir` and the token write, or a state dir that could not take the two lines — is honoured while
#    YOUNG and reclaimed past `REAP_GP_LOCK_STALE_SECONDS` using the lock DIR's own age (`find -mmin`,
#    no `stat`), so no lock can outlive its owner unreclaimable; and a token that cannot be written at
#    all removes the dir it cannot attribute rather than leaving the trap behind.
# 5. `find`, NEVER A SHELL GLOB. A 22k-pack directory expanded with `*.pack` is an ARG_MAX failure,
#    not a listing — the pass would die with `argument list too long` on exactly the boxes it exists
#    for. Every enumeration here is `find … -maxdepth …`.
# 6. INHERITED `GIT_*` IS SCRUBBED AT STARTUP. `git -C "$repo"` is only anchored to `$repo` when
#    `GIT_DIR` / `GIT_COMMON_DIR` / `GIT_OBJECT_DIRECTORY` / … are unset: a wrapper that exported
#    `GIT_DIR` would otherwise make this pass measure, and then repack, a COMPLETELY DIFFERENT
#    object store than the one it named in its own log. `reap-landed-worktrees.sh` learnt this
#    first; the scrub is copied here rather than re-learnt.
#
# ── EXIT CODES (this owner's own vocabulary; `disk-reaper.sh` maps it via `delegate_rc`) ─────────
#   0  pass completed; nothing exceeded a threshold (or everything that did was handled)
#   2  usage error
#   3  fail-closed — a dial is not a number, `lib/bounded.sh` is missing, the pinned watchdog is
#      unusable, the process census could not be read, or the headroom gate refused the repack.
#      Nothing was claimed clean.
#   4  an ACTION failed — a scratch removal failed, or the repack exited non-zero / hit its bound.
#   5  DRY RUN with candidates (this is the dry run doing its job, not a failure)
#   7  DEFERRED — another pass holds this repo's lock, or a live git writer is active in a repo that
#      has work. "Ran, declined, claimed nothing", the routine state of a busy box.
#
# Usage:
#   reap-git-packs.sh --repo PATH [--repo PATH]... [--dry-run|--apply]
#   reap-git-packs.sh --help
#
#   (no mode flag)  dry-run: report what WOULD be removed/repacked; change NOTHING
#   --dry-run       explicit dry-run (wins over REAP_GP_DRY_RUN=0)
#   --apply         armed pass
#   --repo PATH     a checkout to compact (repeatable; a linked worktree dedupes onto its main repo)
#   --help          this text (exit 0)
#
# Env seams:
#   REAP_GP_TMP_MIN_AGE_MINUTES   how old orphaned `tmp_*` scratch must be (default 120)
#   REAP_GP_REPACK_TIMEOUT_SECONDS  wall-clock bound on ONE `git repack` (default 1200). It is below
#                                 `disk-reaper.sh`'s DISK_REAPER_CLASS_TIMEOUT=1800 so a SINGLE slow
#                                 repack is reported by this owner rather than killed by the entry
#                                 point's watchdog — ⛔ the bound is PER REPO, not per pass: a cell
#                                 with several object stores over threshold can still reach the class
#                                 watchdog, which is why the pass also traps TERM and prints its
#                                 SUMMARY before exiting 3 (fail-closed) instead of vanishing.
#   REAP_GP_LOCK_STALE_SECONDS    age past which another pass's lock may be reclaimed (default 1800).
#                                 A LIVE holder's pid always wins regardless of age; an unattributable
#                                 lock is aged from the lock directory itself (minute granularity).
#   REAP_GP_MAX_PACKS             pack-count threshold; below this AND MAX_PACK_MB the repo is KEPT
#   REAP_GP_MAX_PACK_MB           pack-directory size threshold in MiB
#   REAP_GP_MIN_FREE_MB           free-space floor required BEFORE a repack is attempted
#   REAP_GP_STATE_DIR             lock + log dir (default ${HOME:-/tmp}/.pi/agent/state)
#   REAP_GP_LOG                   pass log (default $REAP_GP_STATE_DIR/reap-git-packs.log)
#   REAP_GP_DRY_RUN               0 supplies the default mode only (an explicit flag always wins)
#   REAP_GP_PS_BIN                the process-census binary (default `ps`) — a test seam
#   REAP_GP_DF_BIN                the free-space binary (default `df`) — a test seam
#   REAP_GP_DU_BIN                the pack-size binary (default `du`) — a test seam; the arm it
#                                 exists for is "a `du` that exits non-zero must NOT publish
#                                 pack_mb=0 and read as under-threshold"
#   REAP_GP_TIMEOUT_SECONDS       bound on the probe subprocesses (`ps`, `df`, `du`, `find`)
#                                 (default 120)
#   BOUNDED_LIB                   the bounded-execution helper (default: lib/bounded.sh beside this
#                                 script, then $HOME/.pi/agent/scripts/lib/); a SET-but-missing value
#                                 is a REFUSAL, never a silent different file (#2046)
#   TB_TIMEOUT_BIN                pin the watchdog binary (`timeout`/`gtimeout`); unusable => refusal
#
set -uo pipefail

# ⛔ SCRUBBED BEFORE ANYTHING ELSE READS A REPO. See gate 6 in the header: with `GIT_DIR` (or
# `GIT_COMMON_DIR`, or `GIT_OBJECT_DIRECTORY`) inherited, `git -C "$repo"` resolves to whatever the
# caller's environment says, so this pass would compact an object store it never named.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

SCRIPT_NAME="reap-git-packs.sh"
SELF_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ]; then
    SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd)"
fi

# ── the dials. ONE declaration site per name: `extensions/shared/heartbeat-progress-edges.ts`
# registers the four time/age bounds and its forward check requires exactly one declaration line per
# owner file, so the normalised values live in differently-named (lower-case) variables below.
REAP_GP_TMP_MIN_AGE_MINUTES="${REAP_GP_TMP_MIN_AGE_MINUTES:-120}"
REAP_GP_REPACK_TIMEOUT_SECONDS="${REAP_GP_REPACK_TIMEOUT_SECONDS:-1200}"
REAP_GP_LOCK_STALE_SECONDS="${REAP_GP_LOCK_STALE_SECONDS:-1800}"
# ⛔ DECLARED, NOT MERELY READ. `PROBE_TIMEOUT="${REAP_GP_TIMEOUT_SECONDS:-120}"` is not a declaration of
# the symbol — the LHS names something else — so the registry's forward/reverse scans could not see a
# bound that a hung `ps`/`df`/`find` spends against a dead mount. A review finding, and the reason this
# one gets the same shape as its three siblings.
REAP_GP_TIMEOUT_SECONDS="${REAP_GP_TIMEOUT_SECONDS:-120}"
REAP_GP_MAX_PACKS="${REAP_GP_MAX_PACKS:-50}"
REAP_GP_MAX_PACK_MB="${REAP_GP_MAX_PACK_MB:-4096}"
REAP_GP_MIN_FREE_MB="${REAP_GP_MIN_FREE_MB:-4096}"

REAP_GP_STATE_DIR="${REAP_GP_STATE_DIR:-${HOME:-/tmp}/.pi/agent/state}"
REAP_GP_LOG="${REAP_GP_LOG:-$REAP_GP_STATE_DIR/reap-git-packs.log}"
REAP_GP_PS_BIN="${REAP_GP_PS_BIN:-ps}"
REAP_GP_DF_BIN="${REAP_GP_DF_BIN:-df}"
REAP_GP_DU_BIN="${REAP_GP_DU_BIN:-du}"
PROBE_TIMEOUT="$REAP_GP_TIMEOUT_SECONDS"
DRY_RUN="${REAP_GP_DRY_RUN:-1}"

# ── what the pass accumulates ────────────────────────────────────────────────────────────────────
REPOS_ARG=""
REPOS_N=0
CANDIDATES=0
TMP_REMOVED=0
REPACKED=0
KEPT=0
DEFERRED=0
FAILED=0
FAIL_CLOSED=0
CENSUS_STATUS="unread"

log_line() { printf '%s\n' "$*"; }
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$REAP_GP_LOG" 2>/dev/null || true; }
die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 2; }
num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
now() { date +%s; }
is_dry() { [ "${DRY_RUN:-1}" = 1 ]; }
mode_text() { if is_dry; then printf 'dry-run'; else printf 'apply'; fi; }

usage() {
    if [ -r "${BASH_SOURCE[0]:-}" ]; then
        awk 'NR==1{next} /^set -uo pipefail$/{exit} {sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"
    else
        printf 'usage: %s --repo PATH [--repo PATH]... [--dry-run|--apply]\n' "$SCRIPT_NAME"
    fi
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --apply)   DRY_RUN=0; shift ;;
        --repo)    [ $# -ge 2 ] || die "--repo needs a path"
                   [ -n "$2" ] || die "--repo was given an empty path"
                   REPOS_ARG="${REPOS_ARG}${REPOS_ARG:+
}$2"; shift 2 ;;
        --help|-h) usage ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
done
case "$DRY_RUN" in 0|1) ;; *) die "REAP_GP_DRY_RUN must be 0 or 1 (got '$DRY_RUN')" ;; esac

# ── the SUMMARY, emitted exactly once, by the ONE exit path ──────────────────────────────────────
# `census=` is appended AFTER the fixed field set (never in the middle), so a reader that anchors on
# `SUMMARY class=git-pack repos=` keeps working and the honest state of the census is still printable.
print_summary() {
    log_line "SUMMARY class=git-pack mode=$(mode_text) repos=$REPOS_N candidates=$CANDIDATES tmp_removed=$TMP_REMOVED repacked=$REPACKED kept=$KEPT deferred=$DEFERRED failed=$FAILED census=$CENSUS_STATUS"
    log "SUMMARY mode=$(mode_text) repos=$REPOS_N candidates=$CANDIDATES tmp_removed=$TMP_REMOVED repacked=$REPACKED kept=$KEPT deferred=$DEFERRED failed=$FAILED census=$CENSUS_STATUS"
}

# finish <rc> — the single exit. Ends the pass with the SUMMARY already printed, so a refusal and a
# completed pass are distinguishable only by their rc and `census=`, never by a MISSING ledger.
finish() {
    print_summary
    exit "$1"
}

# ⛔ VALIDATE THE DIALS BY MAGNITUDE AND NORMALISE THEM, NOT JUST ALL-DIGITS. `num` accepts any digit
# string, and these bounds gate a delete and a multi-GB write, so an out-of-range value fails OPEN in
# exactly the direction an operator would use to PROTECT work: `08` is all digits, then `$(( ))` aborts
# on it as an octal literal ("value too great for base"), and `now - 2^64` wraps to `now` in 64-bit
# arithmetic so EVERY file looks aged. The same guard (and the same words) as `reap-runner-work.sh`
# and `reap-lane-venvs.sh`.
_norm_dial() { # <value> -> normalised value on stdout; 1 = not digits, 2 = out of range
    local _v="$1" _n
    case "$_v" in ''|*[!0-9]*) return 1 ;; esac
    _n="${_v#"${_v%%[!0]*}"}"
    [ -n "$_n" ] || _n=0
    [ "${#_n}" -le 9 ] || return 2
    printf '%s' "$_n"
}

# dial_fail <name> <raw> <unit> — the refusal for an unvalidatable bound. It prints its own SUMMARY
# (via `finish`), because a refused pass that leaves no ledger reads as "nothing to do".
dial_fail() { # <name> <raw> <unit>
    printf '%s: ⛔ FAIL-CLOSED at startup — %s=%s is not a whole number of at most 9 digits (digits only, ~31 years at most; a leading-zero value is not read as octal). Nothing was removed or repacked.\n' \
        "$SCRIPT_NAME" "$1" "'$2'" >&2
    printf '%s: %s is read as a count in %s\n' "$SCRIPT_NAME" "$1" "$3" >&2
    CENSUS_STATUS=dial-invalid
    FAIL_CLOSED=1
    finish 3
}

tmp_age_min="$(_norm_dial "$REAP_GP_TMP_MIN_AGE_MINUTES")" \
    || dial_fail REAP_GP_TMP_MIN_AGE_MINUTES "$REAP_GP_TMP_MIN_AGE_MINUTES" "minutes"
repack_bound="$(_norm_dial "$REAP_GP_REPACK_TIMEOUT_SECONDS")" \
    || dial_fail REAP_GP_REPACK_TIMEOUT_SECONDS "$REAP_GP_REPACK_TIMEOUT_SECONDS" "seconds"
lock_stale="$(_norm_dial "$REAP_GP_LOCK_STALE_SECONDS")" \
    || dial_fail REAP_GP_LOCK_STALE_SECONDS "$REAP_GP_LOCK_STALE_SECONDS" "seconds"
max_packs="$(_norm_dial "$REAP_GP_MAX_PACKS")" \
    || dial_fail REAP_GP_MAX_PACKS "$REAP_GP_MAX_PACKS" "packs"
max_pack_mb="$(_norm_dial "$REAP_GP_MAX_PACK_MB")" \
    || dial_fail REAP_GP_MAX_PACK_MB "$REAP_GP_MAX_PACK_MB" "MiB"
min_free_mb="$(_norm_dial "$REAP_GP_MIN_FREE_MB")" \
    || dial_fail REAP_GP_MIN_FREE_MB "$REAP_GP_MIN_FREE_MB" "MiB"
PROBE_TIMEOUT="$(_norm_dial "$PROBE_TIMEOUT")" \
    || dial_fail REAP_GP_TIMEOUT_SECONDS "$PROBE_TIMEOUT" "seconds"

# ── the bounded-execution library (#2046), resolved the way the entry point resolves it ──────────
# ⛔ ONE IMPLEMENTATION, SHARED. A second resolver here is how the two drift; a missing library is a
# REFUSAL, never a pass that quietly ran unbounded.
BOUNDED_LIB="${BOUNDED_LIB:-}"
if [ -z "$BOUNDED_LIB" ]; then
    for cand in "$SELF_DIR/lib/bounded.sh" "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
        [ -n "$cand" ] || continue
        [ -f "$cand" ] && { BOUNDED_LIB="$cand"; break; }
    done
fi
if [ ! -f "$BOUNDED_LIB" ]; then
    printf '%s: ⛔ FAIL-CLOSED — the bounded-execution library is missing (%s)\n' \
        "$SCRIPT_NAME" "${BOUNDED_LIB:-not beside this script ($SELF_DIR/lib/) and not in ${HOME:-}/.pi/agent/scripts/lib/}" >&2
    printf '%s: refusing to start rather than run unbounded subprocesses (#2046)\n' "$SCRIPT_NAME" >&2
    CENSUS_STATUS=library-missing
    FAIL_CLOSED=1
    finish 3
fi
# shellcheck source=lib/bounded.sh
. "$BOUNDED_LIB"
if [ "${TB_TIMEOUT_KIND:-}" = "invalid" ]; then
    printf '%s: ⛔ FAIL-CLOSED — TB_TIMEOUT_BIN=%s cannot be executed\n' "$SCRIPT_NAME" "${TB_TIMEOUT_BIN:-}" >&2
    CENSUS_STATUS=watchdog-invalid
    FAIL_CLOSED=1
    finish 3
fi
tb_bound_tmp || printf '%s: warn: no writable TMPDIR — bounded probes will run without a scratch dir\n' "$SCRIPT_NAME" >&2

mkdir -p "$REAP_GP_STATE_DIR" 2>/dev/null || true

# ── lock (portable `mkdir`, keyed on the canonical <git-common-dir>) ────────────────────────────
# ⛔ `flock` DOES NOT EXIST ON macOS AND GNU `stat -c` IS NOT PORTABLE, so the token is plain text
# inside the acquired directory. ⛔ AND THE FIELDS ARE PARSED, NEVER `s/^pid=//`: that captures the
# whole tail, `num` rejects it, the live-owner check never runs, and every existing lock is then
# declared stale and removed while its owner is LIVE (the defect `reap-duplicate-installs.sh`
# records verbatim).
LOCK_DIR=""
LOCK_HELD=0
release_lock() {
    [ "${LOCK_HELD:-0}" = 1 ] || return 0
    LOCK_HELD=0
    # Only if the token still names THIS pass: a contender that reclaimed the lock owns it now.
    case "$(sed -n 's/^.*pid=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)" in
        "$$") rm -rf "$LOCK_DIR" 2>/dev/null ;;
    esac
    return 0
}
gp_cleanup() {
    release_lock
    command -v tb_bound_cleanup >/dev/null 2>&1 && tb_bound_cleanup
    return 0
}
trap gp_cleanup EXIT

# ⛔ THE CLASS WATCHDOG MUST NOT EAT THE LEDGER. `disk-reaper.sh` runs this owner under
# `DISK_REAPER_CLASS_TIMEOUT` (1800 s) and `REAP_GP_REPACK_TIMEOUT_SECONDS` bounds ONE repack — so a
# cell with several object stores over threshold can reach the class bound. Without this trap the end
# point killed the pass between two repos and the entry point read no SUMMARY at all
# (`census=?`, every tally `?`), the opaque rc 124 the class's own bound exists to prevent. A TERM now
# NAMES the interruption, prints the SUMMARY for the repos that WERE handled, and still exits 3
# (fail-closed): the repos not yet visited are untouched, and the pass claims nothing about them.
trap 'CENSUS_STATUS=interrupted; log_line "disk-reaper: ⛔ class=git-pack INTERRUPTED by the class watchdog mid-pass — the repos NOT yet visited are untouched; this is fail-closed (rc 3), not a completed pass"; log "INTERRUPTED by the class watchdog"; finish 3' TERM INT

# lock_dir_aged — 0 when the lock DIRECTORY itself is older than the bound. ⛔ `find -maxdepth 0
# -mmin` is the portable age primitive here (`-mmin` is in BSD and GNU find; `stat -c` is not, and
# `-newermt` is GNU-only). Minute granularity is the SAFE direction for a bound in seconds: 1800 s
# becomes "older than 30 min", never younger, so a reclaim can only be LATER than the dial asks. A
# `find` that cannot answer is NOT aged — the reclaim then never happens and the pass keeps
# deferring, which is the fail-closed direction for a lock dir this pass does not own.
lock_dir_aged() { # <secs>
    local mins out
    mins=$(( ($1 + 59) / 60 ))
    out="$(tb_timeout "$PROBE_TIMEOUT" find "$LOCK_DIR" -maxdepth 0 -mmin "+$mins" 2>/dev/null)"
    [ -n "$out" ]
}

# write_lock_token — 1 when the token could not be recorded, having removed the dir it could not own.
# ⛔ A LOCK DIR NO ONE CAN ATTRIBUTE IS A LOCK NO ONE MAY RELEASE, so it is never left behind: without
# this, a full state dir (ENOSPC) made the `mkdir` succeed and the token write fail, and every later
# pass then deferred forever — GREEN, because this owner's 7 maps to 6 DEFERRED.
write_lock_token() {
    if printf 'pid=%s\nstarted=%s\n' "$$" "$(now)" >"$LOCK_DIR/token" 2>/dev/null; then
        return 0
    fi
    rm -f "$LOCK_DIR/token" 2>/dev/null
    rmdir "$LOCK_DIR" 2>/dev/null
    LOCK_HELD=0
    log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — lock-uncreatable at $LOCK_DIR (the lock dir was created but its token could not be written, so it was removed rather than left to block every later pass)"
    log "FAIL-CLOSED reason=lock-token-unwritable path=$LOCK_DIR"
    return 1
}

# acquire_lock <canonical-common-dir> — 0 acquired, 1 held by a live/young pass (deferral), 2 lock-uncreatable (fail-closed rc 3).
acquire_lock() {
    local key owner started stamp age
    key="$(printf '%s' "$1" | cksum 2>/dev/null | awk '{print $1}')"
    case "$key" in ''|*[!0-9]*) key="0" ;; esac
    LOCK_DIR="$REAP_GP_STATE_DIR/reap-git-packs-$key.lock"
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_HELD=1
        write_lock_token || return 2
        return 0
    fi
    if [ ! -d "$LOCK_DIR" ]; then
        log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — lock-uncreatable at $LOCK_DIR (state dir missing or unwritable)"
        log "FAIL-CLOSED reason=lock-uncreatable path=$LOCK_DIR"
        return 2
    fi
    owner="$(sed -n 's/^.*pid=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
    started="$(sed -n 's/.*started=\([0-9][0-9]*\).*/\1/p' "$LOCK_DIR/token" 2>/dev/null | head -1)"
    if num "$owner" && kill -0 "$owner" 2>/dev/null; then
        log_line "SKIP reason=lock-held repo=$1 pid=$owner"
        log "SKIP reason=lock-held repo=$1 pid=$owner"
        return 1
    fi
    # ⛔ A LIVE PID WINS AT ANY AGE (above); everything else is decided by AGE, and the age is the
    # lock's OWN — the token's `started=` when it can be read, the DIRECTORY's mtime otherwise. A
    # tokenless lock (killed between `mkdir` and the token write) or a half-written one (pid line
    # present, `started=` not) is therefore honoured while young and RECLAIMED past the bound, exactly
    # as the registry note and this file's header claim. Before this, the tokenless arm returned 1
    # unconditionally: MEASURED with an empty lock dir and REAP_GP_LOCK_STALE_SECONDS=0, the pass exited
    # 7 (`deferred=1`) and left the dir in place, i.e. that object store was never reclaimed again and
    # every pass still read GREEN.
    stamp=""
    if num "$started"; then stamp="$started"; fi
    if [ -n "$stamp" ]; then
        age=$(( $(now) - stamp ))
        if [ "$age" -lt 0 ]; then age=0; fi
        if [ "$age" -lt "$lock_stale" ]; then
            log_line "SKIP reason=lock-held repo=$1 pid=${owner:-?} age=${age}s (< ${lock_stale}s) — not proven live, not broken"
            log "SKIP reason=lock-held repo=$1 pid=${owner:-?} age=${age}s"
            return 1
        fi
    elif ! lock_dir_aged "$lock_stale"; then
        log_line "SKIP reason=lock-held repo=$1 token-unreadable age<${lock_stale}s — honoured (young, unattributable, not broken)"
        log "SKIP reason=lock-held repo=$1 token-unreadable"
        return 1
    else
        log_line "note: reclaiming a STALE lock ($LOCK_DIR — token unreadable, the lock dir itself is older than ${lock_stale}s, so its owner cannot be alive)"
    fi
    log_line "note: reclaiming a STALE lock ($LOCK_DIR, pid ${owner:-?} started ${started:-?} is gone)"
    rm -rf "$LOCK_DIR" 2>/dev/null
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        if [ -d "$LOCK_DIR" ]; then
            log_line "SKIP reason=lock-held repo=$1 path=$LOCK_DIR (lost reclaim race)"
            log "SKIP reason=lock-held repo=$1"
            return 1
        fi
        log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — lock-uncreatable at $LOCK_DIR (post-reclaim mkdir failed)"
        log "FAIL-CLOSED reason=lock-uncreatable path=$LOCK_DIR"
        return 2
    fi
    LOCK_HELD=1
    write_lock_token || return 2
    return 0
}

# ── the process census: FAIL-CLOSED, ANCHORED TO GIT INVOCATIONS ────────────────────────────────
# Two anchored shapes, because git's builtin sub-commands are spelled two ways: a dashed builtin
# (`git-index-pack`, `git-receive-pack` …) and `git <options…> <builtin>`.
GP_WRITER_RE1='(^|[[:space:]]|/)git-(index-pack|pack-objects|repack|gc|receive-pack|fetch-pack|prune|prune-packed|maintenance|multi-pack-index)([[:space:]]|$)'
GP_WRITER_RE2='(^|[[:space:]]|/)git([[:space:]]+[^[:space:]]+)*[[:space:]]+(index-pack|pack-objects|repack|gc|receive-pack|fetch-pack|prune|prune-packed|maintenance|multi-pack-index)([[:space:]]|$)'

CENSUS_HITS=""
# census_read — sets CENSUS_STATUS=ok with CENSUS_HITS (space-separated pids) on success; returns 1
# with CENSUS_STATUS=unreadable when `ps` failed or answered NOTHING. ⛔ AN EMPTY TABLE IS NOT AN
# IDLE BOX: a `ps` that prints nothing (a chroot, a stripped container, a broken PATH) is the one
# reading that would silently license a delete under a live writer.
census_read() {
    local out hits rc=0
    CENSUS_HITS=""
    out="$(tb_timeout "$PROBE_TIMEOUT" "$REAP_GP_PS_BIN" -axo pid=,args= 2>/dev/null)" || rc=$?
    if [ "$rc" != 0 ]; then
        CENSUS_STATUS=unreadable
        return 1
    fi
    # Drop blank lines (BSD `ps` can emit a trailing one); `wc -w`-style emptiness is then real.
    out="$(printf '%s\n' "$out" | sed '/^[[:space:]]*$/d')"
    if [ -z "$out" ]; then
        CENSUS_STATUS=unreadable
        return 1
    fi
    # ⛔ A HERE-STRING, NEVER A PIPE INTO `grep -q` (#841): under `pipefail` the quiet grep exits at
    # its first match and the writer takes SIGPIPE, so a fail-closed gate reports a FALSE NEGATIVE.
    hits="$(grep -E -e "$GP_WRITER_RE1" -e "$GP_WRITER_RE2" <<<"$out" 2>/dev/null)"
    # Exclude this pass itself, its parent wrapper, and anything naming this script. The census is
    # box-wide, so without this every pass would defer on ITS OWN command line.
    if [ -n "$hits" ]; then
        hits="$(printf '%s\n' "$hits" | grep -v -E -e "^[[:space:]]*($$|${PPID:-0})[[:space:]]" -e 'reap-git-packs[.]sh' 2>/dev/null)"
    fi
    CENSUS_STATUS=ok
    [ -n "$hits" ] || return 0
    # Reduce each line to its pid, for the ledger. `awk` over a here-string: no producer process,
    # so no SIGPIPE window.
    CENSUS_HITS="$(printf '%s\n' "$hits" | awk 'NF { print $1 }' | tr '\n' ' ')"
    return 0
}

# ── filesystem probes, POSIX forms only (`df -Pk`, `du -sk`) ────────────────────────────────────
free_kb() { # <path> — filesystem free KiB, or empty when df cannot answer (never read as "enough")
    tb_timeout "$PROBE_TIMEOUT" "$REAP_GP_DF_BIN" -Pk "$1" 2>/dev/null | awk 'NR==2 && $4 ~ /^[0-9]+$/ {print $4}'
}
pack_dir_mb() { # <path> — MiB, or EMPTY when du cannot answer
    # ⛔ EMPTY IS NOT ZERO, and the caller is what makes that true: `''` here means the probe
    # could not answer, so `pack_repo` must fail closed on it rather than coerce it to `0`.
    local kb
    kb="$(tb_timeout "$PROBE_TIMEOUT" "$REAP_GP_DU_BIN" -sk "$1" 2>/dev/null)" || return 0
    kb="${kb%%[[:space:]]*}"
    case "$kb" in ''|*[!0-9]*) return 0 ;; esac
    printf '%s' "$(( kb / 1024 ))"
}

# ── the two phases ──────────────────────────────────────────────────────────────────────────────
# enumerate_aged_scratch <common-dir> — newline-separated aged orphaned `tmp_*` paths.
# ⛔ `find`, NEVER A GLOB: a 22k-entry `objects/pack` expanded by the shell is an ARG_MAX failure on
# precisely the boxes this class exists for. `-mmin +N` is the age gate (BSD and GNU both have it).
enumerate_aged_scratch() {
    local common="$1" obj="$1/objects" packs="$1/objects/pack"
    if [ -d "$packs" ]; then
        tb_timeout "$PROBE_TIMEOUT" find "$packs" -maxdepth 1 -type f \
            \( -name 'tmp_pack_*' -o -name 'tmp_idx_*' -o -name 'tmp_rev_*' \) \
            -mmin "+$tmp_age_min" 2>/dev/null
    fi
    if [ -d "$obj" ]; then
        tb_timeout "$PROBE_TIMEOUT" find "$obj" -maxdepth 2 -type f -name 'tmp_obj_*' \
            -mmin "+$tmp_age_min" 2>/dev/null
    fi
}

# cruft_capable <repo> — does this git's `repack` understand `--cruft` AND `--cruft-expiration`?
# ⛔ `git repack -h`, NEVER `git repack --help`: `--help` invokes the MAN PAGER, so an unattended pass
# would hang in `less` waiting for a keypress instead of probing anything.
# ⛔ AND BOTH SPELLINGS ARE ACCEPTED. Git ≥ 2.44 short help prints the option GROUP names
# (`--[no-]cruft`, `--[no-]cruft-expiration`); older 2.37–2.43 prints the single form
# (`--cruft`, `--cruft-expiration`). A probe that required the modern spelling would silently take
# the legacy path on every Ubuntu 22.04 cell, and one that required the literal would never take the
# cruft path at all.
# ⛔ THE EXIT STATUS IS NOT THE EVIDENCE — THE HELP TEXT IS. `-h` is an UNRECOGNISED option to
# `repack`, so git prints its usage and exits 129 on EVERY version this fleet runs (measured: git
# 2.43.0 → rc=129). Requiring `rc = 0` meant the probe NEVER matched, so every repo on every cell
# silently took the pre-2.37 `-A --unpack-unreachable` path — which turns recent unreachable objects
# LOOSE rather than packing them as cruft, an inode explosion on exactly the 22,147-pack stores this
# class exists for. Only a TIMEOUT (124) makes the probe uninformative; any other status still carries
# git's own usage text, and the two regexes below are what decide.
cruft_capable() {
    local help rc=0
    help="$(tb_timeout "$PROBE_TIMEOUT" git -C "$1" repack -h 2>&1)" || rc=$?
    [ "$rc" = 124 ] && return 1
    [ -n "$help" ] || return 1
    grep -E -q -- '--(\[no-\])?cruft([[:space:]]|$)' <<<"$help" || return 1
    grep -E -q -- '--(\[no-\])?cruft-expiration' <<<"$help" || return 1
    return 0
}

# repack_repo <repo> <pack-count> — 0 ok, non-zero on failure/timeout (the caller maps it to 4).
repack_repo() {
    local repo="$1" count="$2" rc=0
    if cruft_capable "$repo"; then
        if [ "$count" -ge 1000 ]; then
            # ⛔ A 22k-pack directory at the default window/depth does not finish inside any sane
            # bound; `--window=2 --depth=10` keeps delta compression ON (never `-f`/no-reuse) while
            # making the pass linear. `pack.threads=2` avoids single-thread 600s timeouts on
            # multi-thousand-pack partial clones (Git 2.43 rejects `--geometric` with `--stdin-packs`).
            tb_timeout "$repack_bound" git -C "$repo" \
                -c pack.threads=2 -c pack.windowMemory=256m -c gc.auto=0 -c repack.writeBitmaps=false \
                repack -d --cruft --cruft-expiration=2.weeks.ago --quiet --window=2 --depth=10
        else
            tb_timeout "$repack_bound" git -C "$repo" \
                -c pack.threads=1 -c pack.windowMemory=256m -c gc.auto=0 -c repack.writeBitmaps=false \
                repack -d --cruft --cruft-expiration=2.weeks.ago --quiet
        fi
    else
        # Git < 2.37 has no cruft packs. `-A` turns unreachable objects LOOSE rather than deleting
        # them, and `--unpack-unreachable=2.weeks.ago` keeps only the ones that are genuinely old —
        # the pre-cruft spelling of the same safety property.
        tb_timeout "$repack_bound" git -C "$repo" \
            -c pack.threads=1 -c pack.windowMemory=256m -c gc.auto=0 -c repack.writeBitmaps=false \
            repack -A -d --unpack-unreachable=2.weeks.ago --quiet
    fi
    rc=$?
    return "$rc"
}

# process_repo <repo> — the whole policy for ONE checkout. Advances the pass counters; returns 0
# unless a fail-closed condition was reached (which sets FAIL_CLOSED and returns 3-like).
process_repo() {
    local repo="$1" common canon aged pack_count pack_mb over=0
    local n_aged=0 line before_kb after_kb tries=0 packs_raw

    common="$(tb_timeout "$PROBE_TIMEOUT" git -C "$repo" rev-parse --git-common-dir 2>/dev/null)" || common=""
    if [ -z "$common" ]; then
        log_line "SKIP reason=not-a-git-checkout repo=$repo"
        log "SKIP reason=not-a-git-checkout repo=$repo"
        return 0
    fi
    case "$common" in
        /*) ;;
        *)  common="$repo/$common" ;;
    esac
    canon="$(cd "$common" 2>/dev/null && pwd -P)" || canon=""
    if [ -z "$canon" ] || [ ! -d "$canon" ]; then
        log_line "SKIP reason=git-common-dir-unresolvable repo=$repo"
        log "SKIP reason=git-common-dir-unresolvable repo=$repo"
        return 0
    fi
    # Deduplication by CANONICAL common dir happens in the caller's list, so a checkout and its
    # linked worktrees reach this function exactly once and the lock key cannot be stale.
    REPOS_N=$((REPOS_N + 1))
    log_line "REPO $repo common=$canon mode=$(mode_text)"

    # ── measure first, so the census's deferral can be CONDITIONAL on there being work ──────────
    # ⛔ A PROBE THAT COULD NOT ANSWER IS NOT A ZERO (#4471 review, P2). `find`/`du` producing
    # nothing is not the measurement "this pack dir is small" — it is the ABSENCE of one. Published
    # as `packs=0 pack_mb=0` it printed `KEEP reason=under-threshold`, exited 0, and every reader of
    # the SUMMARY (the record, the supervisor, fleet-health's `verdict_git_pack`) read `ok` — for a
    # pack dir over the threshold that this class exists to reclaim. That is a false PASS inside the
    # class that exists to remove false passes, and it contradicts this file's own neighbours, which
    # already refuse on an unreadable probe (`free_kb` is "never read as enough" and its caller
    # refuses; `census_read` refuses `reason=census-unreadable`).
    # ⛔ A pack dir that does NOT EXIST is still a REAL zero — a repo that never packed. The `-d`
    # guard is what separates "no packs" from "could not look", so such a repo cannot red the class.
    probe_unreadable=""
    pack_count=0
    pack_mb=0
    if [ -d "$canon/objects/pack" ]; then
        # ⛔ `packs_raw`, NOT `line`: `line` is the `while IFS= read -r` cursor below, and reusing ONE
        # name for "a count captured from a listing" and "the current candidate path" also made this
        # file read as the #2096 pre-existing-as-evidence shape (the dry-run `WOULD-REMOVE-TMP` row
        # expands `$line`, which a listing-count capture had registered). Different things, different
        # names — the shadowing was the defect, not the verdict line.
        # ⛔ THE LISTING IS CAPTURED WITHOUT A PIPE so its exit status is readable: `find … | wc -l`
        # reported a KILLED or failed `find` as the confident count `0` (a `wc` always answers).
        packs_rc=0
        packs_raw="$(tb_timeout "$PROBE_TIMEOUT" find "$canon/objects/pack" -maxdepth 1 -type f -name '*.pack' 2>/dev/null)" || packs_rc=$?
        if [ "$packs_rc" -ne 0 ]; then
            probe_unreadable="$probe_unreadable pack-count"
        else
            case "$packs_raw" in
                '') pack_count=0 ;;
                *)  pack_count="$(printf '%s\n' "$packs_raw" | awk 'END { print NR }')" ;;
            esac
            case "$pack_count" in ''|*[!0-9]*) pack_count=0; probe_unreadable="$probe_unreadable pack-count" ;; esac
        fi
        pack_mb="$(pack_dir_mb "$canon/objects/pack")"
        case "${pack_mb:-}" in ''|*[!0-9]*) pack_mb=0; probe_unreadable="$probe_unreadable pack-size" ;; esac
    fi
    # ⛔ NOTHING IS REMOVED OR REPACKED ON AN UNKNOWN MEASUREMENT, and the KEEP line never prints an
    # unmeasured number as if it were one. Fail-closed BEFORE the under-threshold early return, which
    # is the line the false PASS came from.
    if [ -n "$probe_unreadable" ]; then
        log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — the pack measurement for $repo could not be read (probe(s):$probe_unreadable), so its pack size and count are UNKNOWN rather than small; nothing was removed or repacked, and this pass claims nothing about it"
        log "FAIL-CLOSED reason=probe-unreadable repo=$repo probes=${probe_unreadable# }"
        FAIL_CLOSED=1
        CENSUS_STATUS="probe-unreadable"
        return 1
    fi
    if [ "$pack_count" -ge "$max_packs" ] || [ "$pack_mb" -ge "$max_pack_mb" ]; then over=1; fi

    # Aged scratch: enumerated into a variable, and the COUNT is what licenses any deletion.
    # ⛔ `while read` over a HERE-STRING, not `for f in $(find …)` — a path with a space would
    # otherwise split into two "files" and one of them would not exist.
    aged="$(enumerate_aged_scratch "$canon")"
    if [ -n "$aged" ]; then
        n_aged="$(printf '%s\n' "$aged" | wc -l)"
        n_aged="${n_aged##*[[:space:]]}"
        case "$n_aged" in ''|*[!0-9]*) n_aged=0 ;; esac
    fi

    if [ "$n_aged" -eq 0 ] && [ "$over" = 0 ]; then
        # ⛔ NO CENSUS IS EVEN CONSULTED HERE, AND THAT IS THE POINT (gate 2): a healthy repo must
        # return 0 on a busy box. `git fetch` runs on these cells constantly; a class that deferred
        # whenever one did would never run.
        KEPT=$((KEPT + 1))
        log_line "KEEP repo=$repo reason=under-threshold packs=$pack_count (< $max_packs) pack_mb=$pack_mb (< $max_pack_mb) aged_tmp=0"
        log "KEEP repo=$repo reason=under-threshold packs=$pack_count pack_mb=$pack_mb"
        return 0
    fi

    # ── the census: fail-closed FIRST, unconditional, before any threshold reasoning ────────────
    if ! census_read; then
        log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — the process census could not be read ('$REAP_GP_PS_BIN -axo pid=,args=' failed or produced no output), so NO git writer could be ruled out; nothing was removed or repacked"
        log "FAIL-CLOSED reason=census-unreadable repo=$repo"
        FAIL_CLOSED=1
        return 1
    fi
    if [ -n "$CENSUS_HITS" ]; then
        DEFERRED=$((DEFERRED + 1))
        log_line "DEFER repo=$repo reason=live-git-writer pids=$CENSUS_HITS aged_tmp=$n_aged over_threshold=$over"
        log "DEFER repo=$repo reason=live-git-writer pids=$CENSUS_HITS"
        return 0
    fi

    # ── the lock, taken only for a repo that HAS work ──────────────────────────────────────────
    local _lrc=0
    acquire_lock "$canon" || _lrc=$?
    if [ "$_lrc" -eq 2 ]; then
        FAIL_CLOSED=1
        CENSUS_STATUS="lock-uncreatable"
        return 1
    elif [ "$_lrc" -ne 0 ]; then
        DEFERRED=$((DEFERRED + 1))
        return 0
    fi

    # ── PHASE A: aged orphaned scratch. Runs BEFORE the headroom gate, on purpose: reclaiming
    # scratch is exactly what creates the headroom the repack needs.
    if [ "$n_aged" -gt 0 ]; then
        CANDIDATES=$((CANDIDATES + n_aged))
        if is_dry; then
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                log_line "WOULD-REMOVE-TMP $line (aged > ${tmp_age_min}m — a killed fetch/index-pack's staged output)"
            done <<<"$aged"
        else
            # ⛔ RE-ASK THE CENSUS IMMEDIATELY BEFORE THE DELETE. Classification can be minutes old on
            # a box whose `du` is slow, and a writer that started in that window owns these files.
            if ! census_read; then
                log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — the process census could not be read at the point of removal; nothing was removed"
                log "FAIL-CLOSED reason=census-unreadable-at-removal repo=$repo"
                FAIL_CLOSED=1
                release_lock
                return 1
            fi
            if [ -n "$CENSUS_HITS" ]; then
                DEFERRED=$((DEFERRED + 1))
                log_line "DEFER repo=$repo reason=live-git-writer-at-removal pids=$CENSUS_HITS"
                log "DEFER repo=$repo reason=live-git-writer-at-removal pids=$CENSUS_HITS"
                release_lock
                return 0
            fi
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                tries=0
                # `rm -f` first: a read-only file fails it, and ONLY then is the mode lifted. A
                # `chmod u+w` on every candidate would cost a fork per file for no reason.
                if rm -f "$line" 2>/dev/null; then
                    tries=1
                else
                    chmod u+w "$line" 2>/dev/null
                    rm -f "$line" 2>/dev/null && tries=1
                fi
                if [ "$tries" = 1 ]; then
                    TMP_REMOVED=$((TMP_REMOVED + 1))
                    log_line "REMOVED-TMP $line"
                else
                    FAILED=$((FAILED + 1))
                    log_line "ERR reason=remove-failed path=$line"
                fi
            done <<<"$aged"
        fi
    fi

    # ── PHASE B: threshold-gated, headroom-guarded repack ─────────────────────────────────────
    if [ "$over" = 1 ]; then
        CANDIDATES=$((CANDIDATES + 1))
        if is_dry; then
            log_line "WOULD-REPACK repo=$repo packs=$pack_count pack_mb=$pack_mb (thresholds: $max_packs packs / $max_pack_mb MB) — a dry run does not invoke git repack"
        else
            if [ "$n_aged" -gt 0 ]; then
                # Re-ask the census if Phase A ran so a writer that started during Phase A defers Phase B.
                if ! census_read; then
                    log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — the process census could not be read before repack; nothing was repacked"
                    log "FAIL-CLOSED reason=census-unreadable-before-repack repo=$repo"
                    FAIL_CLOSED=1
                    release_lock
                    return 1
                fi
                if [ -n "$CENSUS_HITS" ]; then
                    DEFERRED=$((DEFERRED + 1))
                    log_line "DEFER repo=$repo reason=live-git-writer-before-repack pids=$CENSUS_HITS"
                    log "DEFER repo=$repo reason=live-git-writer-before-repack pids=$CENSUS_HITS"
                    release_lock
                    return 0
                fi
            fi
            before_kb="$(free_kb "$canon/objects/pack")"
            case "${before_kb:-}" in
                ''|*[!0-9]*)
                    # ⛔ AN UNREADABLE `df` DOES NOT LICENSE A REPACK. `repack` writes a new pack beside
                    # the old ones, so proceeding on an unknown headroom is how an ENOSPC spiral starts.
                    log_line "disk-reaper: ⛔ class=git-pack FAIL-CLOSED — free space on $canon/objects/pack could not be measured ('$REAP_GP_DF_BIN -Pk'), so the headroom gate cannot be satisfied; repack REFUSED"
                    log "REFUSED-HEADROOM reason=df-unreadable repo=$repo"
                    FAIL_CLOSED=1
                    release_lock
                    return 1 ;;
            esac
            if [ "$(( before_kb / 1024 ))" -lt "$min_free_mb" ]; then
                log_line "disk-reaper: ⛔ class=git-pack REPACK REFUSED-HEADROOM repo=$repo free_mb=$(( before_kb / 1024 )) < $min_free_mb — a repack writes a new pack BESIDE the old ones, so on a box this short it would trade a big object store for an ENOSPC spiral and a multi-GB tmp_pack_*"
                log "REFUSED-HEADROOM repo=$repo free_mb=$(( before_kb / 1024 )) min_free_mb=$min_free_mb"
                FAIL_CLOSED=1
                release_lock
                return 1
            fi
            log_line "REPACK repo=$repo packs=$pack_count pack_mb=$pack_mb free_mb=$(( before_kb / 1024 )) bound=${repack_bound}s"
            log "REPACK repo=$repo packs=$pack_count pack_mb=$pack_mb free_mb=$(( before_kb / 1024 ))"
            repack_repo "$repo" "$pack_count"
            case $? in
                0)  REPACKED=$((REPACKED + 1))
                    after_kb="$(free_kb "$canon/objects/pack")"
                    log_line "REPACKED repo=$repo free_mb_after=$(_mb_or_unknown "$after_kb")"
                    log "REPACKED repo=$repo" ;;
                124)
                    FAILED=$((FAILED + 1))
                    log_line "ERR reason=repack-timeout repo=$repo bound=${repack_bound}s — the pass gave up on ONE repo; the packs it did not consolidate are untouched"
                    log "ERR reason=repack-timeout repo=$repo" ;;
                *)
                    FAILED=$((FAILED + 1))
                    log_line "ERR reason=repack-failed repo=$repo — see git's own message in the pass log"
                    log "ERR reason=repack-failed repo=$repo" ;;
            esac
        fi
    fi

    release_lock
    return 0
}

_mb_or_unknown() { case "${1:-}" in ''|*[!0-9]*) printf 'unknown' ;; *) printf '%s' "$(( $1 / 1024 ))" ;; esac; }

# ── the pass ────────────────────────────────────────────────────────────────────────────────────
{
    log_line "reap-git-packs: pass start mode=$(mode_text) pid=$$ tmp_min_age=${tmp_age_min}m repack_bound=${repack_bound}s lock_stale=${lock_stale}s max_packs=$max_packs max_pack_mb=$max_pack_mb min_free_mb=$min_free_mb watchdog=${TB_TIMEOUT_KIND:-unknown}"
    if [ "${TB_TIMEOUT_KIND:-}" != "timeout" ]; then
        log_line "reap-git-packs: watchdog=$TB_TIMEOUT_KIND — $(tb_watchdog_description); a timeout is still reported as rc=124 (fail-closed)"
    fi
    log "==== pass start mode=$(mode_text) watchdog=${TB_TIMEOUT_KIND:-unknown} ===="
} | tee -a "$REAP_GP_LOG" 2>/dev/null || true

# ⛔ A PASS WITH NO REPO TO SCAN IS A REFUSAL, NOT A MEASURED ZERO. The same rule the entry point
# applies to its own `venv`/`worktree` classes (`no repo to scan`): a class that looked at nothing must
# never report `candidates=0` as if it had looked.
if [ -z "$REPOS_ARG" ]; then
    printf '%s: ⛔ FAIL-CLOSED — no --repo was given, so there is no object store to scan; a pass that scans nothing is not a pass\n' "$SCRIPT_NAME" >&2
    CENSUS_STATUS=no-repos
    FAIL_CLOSED=1
    finish 3
fi

# ⛔ DEDUPLICATED BY CANONICAL <git-common-dir> BEFORE ANY POLICY RUNS. A checkout and each of its
# linked worktrees resolve to ONE object store: scanning it twice would double every counter, and
# repacking it twice would run a multi-GB job while the first was still finishing. The canonical
# form is also the lock key, so the dedupe and the mutual exclusion cannot disagree.
CANON_SEEN=" "
while IFS= read -r _repo; do
    [ -n "$_repo" ] || continue
    _common="$(tb_timeout "$PROBE_TIMEOUT" git -C "$_repo" rev-parse --git-common-dir 2>/dev/null)" || _common=""
    if [ -z "$_common" ]; then
        # Named, not silent: a repo the operator asserted and git cannot use is a datum, and the
        # entry point's own `resolve_repos` reports the same condition the same way.
        log_line "WARN ignoring '$_repo' — git cannot use it here (not a checkout, a dead mount, or dubious ownership)"
        log "WARN repo=$_repo reason=git-cannot-use"
        continue
    fi
    case "$_common" in
        /*) ;;
        *)  _common="$_repo/$_common" ;;
    esac
    _canon="$(cd "$_common" 2>/dev/null && pwd -P)" || _canon=""
    if [ -z "$_canon" ]; then
        log_line "WARN ignoring '$_repo' — its <git-common-dir> ($_common) does not resolve"
        log "WARN repo=$_repo reason=common-dir-unresolvable"
        continue
    fi
    case "$CANON_SEEN" in
        *" $_canon "*)
            log_line "DEDUPE repo=$_repo common=$_canon (already covered by an earlier --repo sharing this object store)"
            continue ;;
    esac
    CANON_SEEN="$CANON_SEEN$_canon "
    process_repo "$_repo" || break
done <<<"$REPOS_ARG"

if [ "$REPOS_N" -eq 0 ]; then
    # Every named repo was unreadable: nothing was scanned, so nothing may be claimed.
    CENSUS_STATUS=no-repos
    FAIL_CLOSED=1
fi

# ── the verdict: fail-closed > action-failed > deferred > dry-run candidates > ok ───────────────
if [ "$FAIL_CLOSED" = 1 ]; then
    finish 3
fi
if [ "$FAILED" -gt 0 ]; then
    finish 4
fi
if [ "$DEFERRED" -gt 0 ]; then
    finish 7
fi
if is_dry && [ "$CANDIDATES" -gt 0 ]; then
    finish 5
fi
finish 0
