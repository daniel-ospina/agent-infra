#!/usr/bin/env bash
# Closed scratch only. Dry run is the default, 5 means eligible work.
set -u
mode=dry-run
root="${REAP_TMP_ROOT-/tmp}"
age="${REAP_TMP_MIN_AGE_SECONDS-86400}"
budget="${REAP_TMP_TIMEOUT_SECONDS-1500}"

refuse() {
    printf 'reap-tmp-scratch: SKIP reason=%s\n' "$1" >&2
    printf 'reap-tmp-scratch: SUMMARY class=tmp-scratch mode=%s census=unreadable candidates=? reaped=? kept=? unmeasurable=? failed=? would_free_mb=?\n' "$mode"
    exit 3
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dry-run|--apply) mode="${1#--}" ;;
        --root) shift; root="${1:-}" ;;
        --min-age) shift; age="${1:-}" ;;
        --help|-h) echo "Usage: $0 [--dry-run|--apply] [--root DIR] [--min-age SECONDS]"; exit 0 ;;
        *) refuse invalid-argument ;;
    esac
    [ "$#" -gt 0 ] || refuse missing-value
    shift
done
for n in "$age" "$budget"; do
    case "$n" in ''|0*|*[!0-9]*|??????????*) refuse invalid-age-or-timeout ;; esac
done
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" || refuse script-directory
. "${BOUNDED_LIB:-$SCRIPT_DIR/lib/bounded.sh}" || refuse watchdog-unavailable
trap 'tb_watchdogs_reap; tb_bound_cleanup' EXIT
worker=(python3 -IB "$SCRIPT_DIR/lib/tmp_scratch.py" "$root" "$mode" "$age")
if [ -n "${REAP_TMP_WATCHDOG_SECONDS:-}" ]; then
    # Stay in run_class's process group. The worker also enforces this
    # deadline so a standalone invocation cannot disable its own bound.
    case "$REAP_TMP_WATCHDOG_SECONDS" in *[!0-9]*|??????????*) refuse invalid-watchdog ;; esac
    limit=$((10#$REAP_TMP_WATCHDOG_SECONDS))
    [ "$limit" -gt 0 ] && [ "$limit" -le "$budget" ] || refuse invalid-watchdog
    "${worker[@]}" "$limit"
else
    if [ "$TB_TIMEOUT_KIND" = internal ]; then tb_bound_tmp || refuse watchdog-space-unavailable; fi
    tb_timeout "$budget" "${worker[@]}" "$budget"
fi
rc=$?
case "$rc" in
    0|4|5) exit "$rc" ;;
    *) refuse "probe-or-worker-failed-rc-$rc" ;;
esac
