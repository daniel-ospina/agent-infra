#!/usr/bin/env bash
# reap-system-logs.test.sh — hermetic self-check for scripts/reap-system-logs.sh (agent-infra#4361).
# Fixtures: a stubbed `du` (map file), `journalctl`, `truncate` and `sudo`. No real logs are touched.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWNER="$HERE/reap-system-logs.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
eq()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got: $1, want: $2)"; fi; }
has() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (missing: $2)" ;; esac; }
hasnt(){ case "$1" in *"$2"*) bad "$3 (unexpected: $2)" ;; *) ok "$3" ;; esac; }

T="$(mktemp -d "${TMPDIR:-/tmp}/reap-logs-test.XXXXXX")"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/bin"

# du stub: `du -sk <path>` answers the KiB in $DU_MAP, or fails.
cat > "$T/bin/du" <<'SH'
#!/bin/sh
path=""
for a in "$@"; do case "$a" in -*) ;; *) path="$a" ;; esac; done
v="$(awk -F'\t' -v p="$path" '$1 == p { print $2; exit }' "$DU_MAP" 2>/dev/null)"
[ -n "$v" ] || exit 1
printf '%s\t%s\n' "$v" "$path"
SH
# journalctl stub: logs calls; on --vacuum-size=NM shrinks $FIX_JOURNAL to N*1024 KiB.
cat > "$T/bin/journalctl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$JC_LOG"
[ "${JC_FAIL:-0}" = 1 ] && { printf 'journalctl failed\n' >&2; exit 1; }
for a in "$@"; do
    case "$a" in
        --vacuum-size=*)
            mb="${a#--vacuum-size=}"; mb="${mb%M}"
            tmp="$DU_MAP.tmp"
            awk -F'\t' -v OFS='\t' -v p="$FIX_JOURNAL" -v k="$((mb * 1024))" \
                '$1 == p { $2 = k } { print }' "$DU_MAP" >"$tmp" && mv -f "$tmp" "$DU_MAP"
            ;;
    esac
done
exit 0
SH
# truncate stub: logs the call, zeroes the real fixture file and its du-map entry.
cat > "$T/bin/truncate" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$TR_LOG"
[ "${TR_FAIL:-0}" = 1 ] && { printf 'truncate denied\n' >&2; exit 1; }
[ "$1" = "-s" ] && [ "$2" = 0 ] && shift 2
f="${1:-}"
[ -n "$f" ] && : >"$f" 2>/dev/null
tmp="$DU_MAP.tmp"
awk -F'\t' -v OFS='\t' -v p="$f" '$1 == p { $2 = 0 } { print }' "$DU_MAP" >"$tmp" && mv -f "$tmp" "$DU_MAP"
exit 0
SH
# sudo stub: records the call and executes it (or fails when SUDO_FAIL=1).
cat > "$T/bin/sudo" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$SUDO_LOG"
[ "${SUDO_FAIL:-0}" = 1 ] && { printf 'sudo: a password is required\n' >&2; exit 1; }
[ "$1" = "-n" ] && shift
exec "$@"
SH
chmod +x "$T/bin"/*

run_logs() { # <env...> -- <owner args...>
    (
        PATH="$T/bin:$PATH"
        export REAP_LOGS_JOURNALCTL_BIN="$T/bin/journalctl"
        export REAP_LOGS_DU_BIN="$T/bin/du"
        export REAP_LOGS_TRUNCATE_BIN="$T/bin/truncate"
        export REAP_LOGS_SUDO_BIN="$T/bin/sudo"
        bash "${REAP_SYSTEM_LOGS_OWNER:-$OWNER}" "$@"
    )
}

setup_fixture() { # <journal-kb> <syslog-kb>
    rm -rf "$T/fx"; mkdir -p "$T/fx/journal"
    : > "$T/fx/syslog"
    printf '%s\t%s\n%s\t%s\n' "$T/fx/journal" "$1" "$T/fx/syslog" "$2" > "$T/DU_MAP"
    : > "$T/jc.log"; : > "$T/tr.log"; : > "$T/sudo.log"
    export DU_MAP="$T/DU_MAP" JC_LOG="$T/jc.log" TR_LOG="$T/tr.log" SUDO_LOG="$T/sudo.log"
    export FIX_JOURNAL="$T/fx/journal"
}
run_fx() { # <args...>
    run_logs --journal-max-mb 100 --syslog-max-mb 100 "$@"
}
# We need env seams instead of flags; use env prefix assignments.
run_fx_env() {
    REAP_LOGS_JOURNAL_DIRS="$T/fx/journal" REAP_LOGS_FILES="$T/fx/syslog" \
    REAP_LOGS_JOURNAL_MAX_MB="${JMAX:-100}" REAP_LOGS_SYSLOG_MAX_MB="${SMAX:-100}" \
    run_logs "$@"
}

echo " A. under threshold: nothing touched, clean rc 0"
setup_fixture 20480 4096
out="$(run_fx_env --apply 2>&1)"; rc=$?
eq "$rc" "0" "A under-threshold apply exits 0 (rc=$rc)"
has "$out" "SUMMARY class=logs census=ok" "A summary published"
has "$out" "candidates=0 reaped=0" "A no candidates and no actions"
eq "$(wc -l < "$T/jc.log" | tr -d ' ')" "0" "A journalctl was never invoked"
eq "$(wc -l < "$T/tr.log" | tr -d ' ')" "0" "A truncate was never invoked"

echo " B. dry-run over threshold: reports work, performs nothing, exits 5"
setup_fixture 307200 614400   # 300MB journal, 600MB syslog
out="$(run_fx_env --dry-run 2>&1)"; rc=$?
eq "$rc" "5" "B dry-run with work present exits 5 (rc=$rc)"
has "$out" "WOULD-VACUUM" "B reports the journal vacuum candidate"
has "$out" "WOULD-TRUNCATE $T/fx/syslog" "B reports the syslog truncate candidate"
has "$out" "candidates=2 reaped=0" "B counts two candidates, reaps none"
eq "$(wc -l < "$T/jc.log" | tr -d ' ')" "0" "B dry-run invokes no journalctl verb"
eq "$(wc -l < "$T/tr.log" | tr -d ' ')" "0" "B dry-run invokes no truncate verb"
[ -s "$T/fx/syslog" ] || :   # empty file fine; size is from the map, not the file

echo " C. apply over threshold: rotates+vacuums journal and truncates syslog in place"
setup_fixture 307200 614400
out="$(run_fx_env --apply 2>&1)"; rc=$?
eq "$rc" "0" "C apply over threshold exits 0 (rc=$rc)"
has "$out" "REAPED journal how=journalctl-vacuum-size max_mb=100" "C journal vacuum recorded with its bound"
has "$out" "REAPED $T/fx/syslog how=truncate-in-place" "C syslog truncate recorded in place"
has "$out" "reaped=2" "C reaped=2"
has "$(cat "$T/jc.log")" "--rotate" "C journalctl --rotate ran before the vacuum"
has "$(cat "$T/jc.log")" "--vacuum-size=100M" "C journalctl --vacuum-size=100M ran"
has "$(cat "$T/tr.log")" "-s 0 $T/fx/syslog" "C truncate -s 0 ran on the oversized syslog"
has "$out" "freed_mb=800" "C credits the measured shrink (200MB journal + 600MB syslog)"
# the fixture map really moved: 300MB -> 100MB and 600MB -> 0
eq "$(awk -F'\t' '$1 == ENVIRON["FIX_JOURNAL"] { print $2 }' "$T/DU_MAP")" "102400" "C journal size after vacuum is the max"
eq "$(awk -F'\t' '$1 ~ /syslog$/ { print $2 }' "$T/DU_MAP")" "0" "C syslog size after truncate is 0"

echo " D. symlinks are never followed"
setup_fixture 1024 614400
mkdir -p "$T/fx/logdir"; printf 'x%.0s' $(seq 1 10) > "$T/fx/logdir/target"
rm -f "$T/fx/syslog"; ln -s "$T/fx/logdir/target" "$T/fx/syslog"
out="$(run_fx_env --apply 2>&1)"; rc=$?
eq "$rc" "0" "D an OVER-THRESHOLD symlink path exits 0 (rc=$rc)"
has "$out" "KEPT   $T/fx/syslog reason=symlink" "D the over-threshold symlink is KEPT with its reason"
eq "$(wc -l < "$T/tr.log" | tr -d ' ')" "0" "D truncate was never called on the symlink"
eq "$(cat "$T/fx/logdir/target")" "xxxxxxxxxx" "D the symlink target was NOT truncated either"

echo " E. privilege failure is a named failure (rc 4), never a silent skip"
setup_fixture 307200 614400
out="$(SUDO_FAIL=1 run_fx_env --apply 2>&1)"; rc=$?
eq "$rc" "4" "E failing sudo makes the apply exit 4 (rc=$rc)"
has "$out" "reason=rotate-failed" "E journal rotate failure is named"
has "$out" "reason=truncate-failed" "E syslog truncate failure is named"
has "$out" "failed=2" "E failed=2 counted"

echo " F. an unanswerable size fails closed (census=partial, rc 3, no action)"
setup_fixture 1024 1024
printf 'other\t1\n' > "$T/DU_MAP"   # neither fixture path is in the map -> du exits 1
out="$(run_fx_env --apply 2>&1)"; rc=$?
eq "$rc" "3" "F unmeasurable du exits 3 (rc=$rc)"
has "$out" "census=partial" "F census is partial"
has "$out" "unmeasurable=2" "F counts the unmeasurable sinks"
has "$out" "kept=0" "F an unmeasurable journal is NOT ALSO reported as under-threshold/kept"
eq "$(wc -l < "$T/jc.log" | tr -d ' ')" "0" "F nothing vacuumed on an unreadable census"
eq "$(wc -l < "$T/tr.log" | tr -d ' ')" "0" "F nothing truncated on an unreadable census"

echo " G. garbage seams are refused at startup"
out="$(REAP_LOGS_JOURNAL_MAX_MB=0 REAP_LOGS_JOURNAL_DIRS="$T/fx/journal" REAP_LOGS_FILES="$T/fx/syslog" run_logs --dry-run 2>&1)"; rc=$?
eq "$rc" "2" "G zero journal bound is refused (rc=$rc)"
out="$(REAP_LOGS_SYSLOG_MAX_MB=nope REAP_LOGS_JOURNAL_DIRS="$T/fx/journal" REAP_LOGS_FILES="$T/fx/syslog" run_logs --dry-run 2>&1)"; rc=$?
eq "$rc" "2" "G non-numeric syslog bound is refused (rc=$rc)"

printf '\npassed=%d failed=%d\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
