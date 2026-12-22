#!/usr/bin/env bash
# reap-system-logs.sh — bound the CELL's own OS logs (class=logs, agent-infra#4361).
#
# THE MEASURED DEFECT (2026-12-19, pi-cell-4 at 242G/252G = 0 bytes free on `/`): /var/log/syslog had
# grown to 12.6G and /var/log/journal to 4.1G. Clearing them by hand (`journalctl --vacuum-size=200M`
# plus `truncate -s 0 /var/log/syslog`) reclaimed ~17G and unblocked the box — but NOTHING in the
# disk-reaper family owned these two sinks, so they could fill the disk again and the reaper would
# report every other class healthy while the box hit ENOSPC.
#
# WHAT THIS CLASS DOES — and what it never does:
#   * JOURNAL (`/var/log/journal`, `/run/log/journal`): only when the measured size exceeds
#     REAP_LOGS_JOURNAL_MAX_MB (default 256), run `journalctl --rotate` then
#     `journalctl --vacuum-size=<MAX>M`. The vacuum is journald's own safe reclaim; we never delete
#     journal files by hand while journald is running.
#   * SYSLOG-TYPE REGULAR FILES (`/var/log/syslog`, `/var/log/messages`, `/var/log/kern.log`,
#     `/var/log/auth.log`, `/var/log/daemon.log`): only when a file is over REAP_LOGS_SYSLOG_MAX_MB
#     (default 256), TRUNCATE IT IN PLACE (`truncate -s 0`). Never `rm`: the writer (rsyslog/syslogd)
#     holds the inode open, and deleting it would not free the bytes until restart. Symlinks and
#     non-regular paths are KEPT, never followed.
#   * NOTHING BELOW THE THRESHOLD IS TOUCHED. A healthy box takes one bounded `du` (or two) and
#     reports kept=N; a dry run removes nothing and exits 5 only when work is present.
#   * Root: the actions are run directly when euid=0, otherwise through `sudo -n` (verified available on
#     the cells). No privilege ⇒ an over-threshold candidate is an ERR (failed=, rc 4), never a silent
#     skip. A dry run needs no privilege.
#
# BOUNDED EXECUTION: every du / journalctl / truncate runs through scripts/lib/bounded.sh
# (REAP_LOGS_CMD_TIMEOUT_SECONDS, default 60). A missing bounded library is FAIL-CLOSED at startup.
#
# Exit codes: 0 ok · 2 usage/garbage seam · 3 fail-closed (census unreadable / library missing) ·
#             4 a reclaim failed · 5 dry run with work present.
set -uo pipefail

SCRIPT_NAME="reap-system-logs.sh"
CLASS_NAME="logs"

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
    printf '%s: FAIL-CLOSED at startup — TB_TIMEOUT_BIN=%s cannot be executed; refusing to run unbounded\n' \
        "$SCRIPT_NAME" "${TB_TIMEOUT_BIN:-}" >&2
    exit 3
fi

JOURNAL_MAX_MB="${REAP_LOGS_JOURNAL_MAX_MB:-256}"
SYSLOG_MAX_MB="${REAP_LOGS_SYSLOG_MAX_MB:-256}"
CMD_TIMEOUT="${REAP_LOGS_CMD_TIMEOUT_SECONDS:-60}"
JOURNALCTL_BIN="${REAP_LOGS_JOURNALCTL_BIN:-journalctl}"
DU_BIN="${REAP_LOGS_DU_BIN:-du}"
TRUNCATE_BIN="${REAP_LOGS_TRUNCATE_BIN:-truncate}"
SUDO_BIN="${REAP_LOGS_SUDO_BIN:-sudo}"
# `-` not `:-`: an explicitly empty list DISARMS that arm (a documented seam for tests and operators).
JOURNAL_DIRS="${REAP_LOGS_JOURNAL_DIRS-/var/log/journal /run/log/journal}"
SYSLOG_FILES="${REAP_LOGS_FILES-/var/log/syslog /var/log/messages /var/log/kern.log /var/log/auth.log /var/log/daemon.log}"
DRY_RUN="${REAP_LOGS_DRY_RUN:-1}"

usage() {
    printf '%s [--dry-run|--apply] [--help]\n' "$SCRIPT_NAME"
    printf '  bounds /var/log/journal by journald vacuum-size (default %s MB) and truncated syslog files\n' "$JOURNAL_MAX_MB"
    printf '  in place above %s MB. --dry-run (default) reports only; --apply performs the bounded reclaim.\n' "$SYSLOG_MAX_MB"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --apply)   DRY_RUN=0; shift ;;
        --help|-h) usage; exit 0 ;;
        *) printf '%s: unknown argument: %s (see --help)\n' "$SCRIPT_NAME" "$1" >&2; exit 2 ;;
    esac
done

_seam_ok() { # <name> <value> — positive whole number, <=9 digits
    local n
    case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
    case "${2}" in 0*) return 1 ;; esac
    n="${2#"${2%%[!0]*}"}"
    [ "${#n}" -le 9 ]
}
_seam_ok REAP_LOGS_JOURNAL_MAX_MB "$JOURNAL_MAX_MB" || { printf '%s: FAIL-CLOSED — REAP_LOGS_JOURNAL_MAX_MB must be a positive whole number of MB (got %s)\n' "$SCRIPT_NAME" "'$JOURNAL_MAX_MB'" >&2; exit 2; }
_seam_ok REAP_LOGS_SYSLOG_MAX_MB "$SYSLOG_MAX_MB" || { printf '%s: FAIL-CLOSED — REAP_LOGS_SYSLOG_MAX_MB must be a positive whole number of MB (got %s)\n' "$SCRIPT_NAME" "'$SYSLOG_MAX_MB'" >&2; exit 2; }
_seam_ok REAP_LOGS_CMD_TIMEOUT_SECONDS "$CMD_TIMEOUT" || { printf '%s: FAIL-CLOSED — REAP_LOGS_CMD_TIMEOUT_SECONDS must be a positive whole number (got %s)\n' "$SCRIPT_NAME" "'$CMD_TIMEOUT'" >&2; exit 2; }
case "$DRY_RUN" in 0|1) ;; *) printf '%s: FAIL-CLOSED — REAP_LOGS_DRY_RUN must be 0 or 1 (got %s)\n' "$SCRIPT_NAME" "'$DRY_RUN'" >&2; exit 2 ;; esac

log_line() { printf '%s\n' "$*"; }
is_dry() { [ "$DRY_RUN" = "1" ]; }

CENSUS="ok"; CANDIDATES=0; REAPED=0; KEPT=0; UNMEASURABLE=0; FAILED=0; FREED_MB=0; WOULD_FREE_MB=0
JOURNAL_MB=0; SYSLOG_MB=0
UID_NOW="$(id -u 2>/dev/null || printf '')"

path_kb() { # <path> — allocated KiB via du -sk, bounded; rc 1 when it cannot answer
    local out kb
    out="$(tb_timeout "$CMD_TIMEOUT" "$DU_BIN" -sk "$1" 2>/dev/null)" || return 1
    kb="${out%%[[:space:]]*}"
    case "$kb" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$kb"
}

run_priv() { # execute a bounded action directly as root or via `sudo -n`
    if [ "$UID_NOW" = "0" ]; then
        tb_timeout "$CMD_TIMEOUT" "$@"
        return $?
    fi
    if [ -n "$SUDO_BIN" ] && command -v -- "$SUDO_BIN" >/dev/null 2>&1; then
        tb_timeout "$CMD_TIMEOUT" "$SUDO_BIN" -n "$@"
        return $?
    fi
    return 126
}

# ── journal arm ────────────────────────────────────────────────────────────────────────────────
journal_total_kb=0
journal_dirs_seen=0
journal_unmeas=0
_had_f=0; case $- in *f*) _had_f=1 ;; esac
set -f
for d in $JOURNAL_DIRS; do
    set +f; [ -d "$d" ] || { set -f; continue; }; set -f
    journal_dirs_seen=$((journal_dirs_seen + 1))
    if _kb="$(path_kb "$d")"; then
        journal_total_kb=$((journal_total_kb + _kb))
    else
        UNMEASURABLE=$((UNMEASURABLE + 1))
        journal_unmeas=$((journal_unmeas + 1))
        log_line "reap-system-logs: KEPT   $d reason=unmeasurable-size ('$DU_BIN -sk' could not size the journal dir; NOT vacuumed)"
    fi
done
[ "$_had_f" = 1 ] || set +f
JOURNAL_MB=$((journal_total_kb / 1024))
# If any existing journal dir could not be sized, the aggregate is UNKNOWN: the per-dir unmeasurable
# line above is the verdict (census=partial, rc 3) and no aggregate under/over-threshold claim is made.
if [ "$journal_dirs_seen" -gt 0 ] && [ "$journal_unmeas" -eq 0 ]; then
    if [ "$journal_total_kb" -gt $((JOURNAL_MAX_MB * 1024)) ]; then
        _excess_mb=$((JOURNAL_MB - JOURNAL_MAX_MB))
        [ "$_excess_mb" -lt 0 ] && _excess_mb=0
        CANDIDATES=$((CANDIDATES + 1))
        if is_dry; then
            WOULD_FREE_MB=$((WOULD_FREE_MB + _excess_mb))
            log_line "reap-system-logs: WOULD-VACUUM journal dirs=${JOURNAL_DIRS} journal_mb=${JOURNAL_MB} max_mb=${JOURNAL_MAX_MB} would_free_mb=${_excess_mb} (journalctl --rotate + --vacuum-size=${JOURNAL_MAX_MB}M)"
        else
            _out="$(run_priv "$JOURNALCTL_BIN" --rotate 2>&1)"; _rc=$?
            if [ "$_rc" -ne 0 ]; then
                FAILED=$((FAILED + 1))
                log_line "reap-system-logs: ERR    journal reason=rotate-failed rc=${_rc} ($(printf '%s' "$_out" | head -1))"
            else
                _out="$(run_priv "$JOURNALCTL_BIN" --vacuum-size="${JOURNAL_MAX_MB}M" 2>&1)"; _rc=$?
                if [ "$_rc" -ne 0 ]; then
                    FAILED=$((FAILED + 1))
                    log_line "reap-system-logs: ERR    journal reason=vacuum-failed rc=${_rc} ($(printf '%s' "$_out" | head -1))"
                else
                    _after_kb=0
                    for d in $JOURNAL_DIRS; do
                        set +f; [ -d "$d" ] || { set -f; continue; }; set -f
                        if _kb="$(path_kb "$d")"; then _after_kb=$((_after_kb + _kb)); fi
                    done
                    [ "$_had_f" = 1 ] || set +f
                    _after_mb=$((_after_kb / 1024))
                    _freed=$((JOURNAL_MB - _after_mb)); [ "$_freed" -lt 0 ] && _freed=0
                    FREED_MB=$((FREED_MB + _freed))
                    REAPED=$((REAPED + 1))
                    JOURNAL_MB=$_after_mb
                    log_line "reap-system-logs: REAPED journal how=journalctl-vacuum-size max_mb=${JOURNAL_MAX_MB} journal_mb_after=${_after_mb} freed_mb=${_freed}"
                fi
            fi
        fi
    else
        KEPT=$((KEPT + 1))
        log_line "reap-system-logs: KEPT   journal reason=under-threshold journal_mb=${JOURNAL_MB} max_mb=${JOURNAL_MAX_MB}"
    fi
fi

# ── syslog-type file arm ───────────────────────────────────────────────────────────────────────
_had_f=0; case $- in *f*) _had_f=1 ;; esac
set -f
for f in $SYSLOG_FILES; do
    set +f
    if [ -L "$f" ]; then
        set -f
        KEPT=$((KEPT + 1))
        log_line "reap-system-logs: KEPT   $f reason=symlink (never followed in a truncate path)"
        continue
    fi
    if [ ! -e "$f" ]; then set -f; continue; fi
    if [ ! -f "$f" ]; then
        set -f
        KEPT=$((KEPT + 1))
        log_line "reap-system-logs: KEPT   $f reason=not-regular"
        continue
    fi
    set -f
    if _kb="$(path_kb "$f")"; then
        _mb=$((_kb / 1024))
        SYSLOG_MB=$((SYSLOG_MB + _mb))
        if [ "$_kb" -gt $((SYSLOG_MAX_MB * 1024)) ]; then
            _excess_mb=$((_mb - SYSLOG_MAX_MB)); [ "$_excess_mb" -lt 0 ] && _excess_mb=0
            CANDIDATES=$((CANDIDATES + 1))
            if is_dry; then
                WOULD_FREE_MB=$((WOULD_FREE_MB + _excess_mb))
                log_line "reap-system-logs: WOULD-TRUNCATE $f size_mb=${_mb} max_mb=${SYSLOG_MAX_MB} would_free_mb=${_excess_mb} (truncate in place; never rm)"
            else
                _out="$(run_priv "$TRUNCATE_BIN" -s 0 "$f" 2>&1)"; _rc=$?
                if [ "$_rc" -ne 0 ]; then
                    FAILED=$((FAILED + 1))
                    log_line "reap-system-logs: ERR    $f reason=truncate-failed rc=${_rc} ($(printf '%s' "$_out" | head -1))"
                else
                    _after_kb="$(path_kb "$f" 2>/dev/null)" || _after_kb=0
                    _after_mb=$((_after_kb / 1024))
                    _freed=$((_mb - _after_mb)); [ "$_freed" -lt 0 ] && _freed=0
                    FREED_MB=$((FREED_MB + _freed))
                    SYSLOG_MB=$((SYSLOG_MB - _freed))
                    REAPED=$((REAPED + 1))
                    log_line "reap-system-logs: REAPED $f how=truncate-in-place size_mb=${_mb} size_mb_after=${_after_mb} freed_mb=${_freed}"
                fi
            fi
        else
            KEPT=$((KEPT + 1))
            log_line "reap-system-logs: KEPT   $f reason=under-threshold size_mb=${_mb} max_mb=${SYSLOG_MAX_MB}"
        fi
    else
        UNMEASURABLE=$((UNMEASURABLE + 1))
        log_line "reap-system-logs: KEPT   $f reason=unmeasurable-size ('$DU_BIN -sk' could not size the file; NOT truncated)"
    fi
done
[ "$_had_f" = 1 ] || set +f

if [ "$UNMEASURABLE" -gt 0 ] && [ "$CENSUS" = ok ]; then CENSUS="partial"; fi
PASS_RC=0
if [ "$FAILED" -gt 0 ]; then PASS_RC=4
elif [ "$UNMEASURABLE" -gt 0 ]; then PASS_RC=3
elif is_dry && [ "$CANDIDATES" -gt 0 ]; then PASS_RC=5
fi

log_line "reap-system-logs: SUMMARY class=${CLASS_NAME} census=${CENSUS} candidates=${CANDIDATES} reaped=${REAPED} kept=${KEPT} unmeasurable=${UNMEASURABLE} failed=${FAILED} freed_mb=${FREED_MB} would_free_mb=${WOULD_FREE_MB} journal_mb=${JOURNAL_MB} syslog_mb=${SYSLOG_MB} journal_max_mb=${JOURNAL_MAX_MB} syslog_max_mb=${SYSLOG_MAX_MB}"
exit "$PASS_RC"
