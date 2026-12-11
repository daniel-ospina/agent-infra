#!/usr/bin/env bash
# disk-reaper-4460.test.sh — the four mechanisms #4377's review found UNTESTED, pinned so a revert
# cannot pass.
#
# Run: bash scripts/disk-reaper-4460.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ WHY THIS SUITE EXISTS (agent-infra#4336, and #4377 P1-2). The PR that fixes "a check that reports
# OK while doing nothing" shipped its own central claim with NEITHER half pinned: the reviewer ran two
# mutations against the suite set and BOTH stayed GREEN —
#
#   M1  revert the exit-8 escalation to `exit 0`     → no test went RED
#   M2  restore the fixed 40960 MB trigger           → no test went RED
#
# — i.e. the escalation was a claim, not a mechanism, which is the exact class #4336 names. Every row
# below is written so that its mutation reddens THIS suite (the mapping is in the row comments). The
# two mutations were replayed when this landed; the transcript is on PR #4377.
#
# ⛔ SCOPE, STATED NARROWLY. Four mechanisms, one row group each:
#   A  P0-1  the lock owner's uid is readable on a BSD-userland box (D3 was inert on macOS)
#   B  P1-1  the skip streak is PER CADENCE, and 3 consecutive CACHE skips do not redden the unit
#   C  P1-2а the escalation reaches exit 8 after SKIP_ALERT_AFTER consecutive skips   (kills M1)
#   D  P1-2б + P2-1  the derived trigger clears on a small filesystem                 (kills M2)
# It does not re-test the class policies, the unit rendering or the record — the existing suites own
# those, and this suite must stay cheap enough to be worth running on every PR.
#
# ⛔ HERMETIC: every run uses a temp STATE_DIR (the brief for this lane says never run the reaper
# against `/`), every lock is a fixture, `df` is a stub, and `sudo` is a recorder that never elevates.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAPER="$HERE/disk-reaper.sh"
BOUNDED_LIB="$HERE/lib/bounded.sh"
[ -f "$REAPER" ]      || { printf 'FATAL: %s missing\n' "$REAPER"; exit 1; }
[ -f "$BOUNDED_LIB" ] || { printf 'FATAL: %s missing\n' "$BOUNDED_LIB"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/disk-reaper-4460-test.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)"
trap 'chmod -R u+rwX "$T" 2>/dev/null; rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
assert_eq()     { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (missing: $2)" ;; esac; }
assert_missing()  { case "$1" in *"$2"*) bad "$3 (unexpectedly present: $2)" ;; *) ok "$3" ;; esac; }

# run_pass <state-dir> <extra env assignments…> -- <reaper args…>
# Executes the REAL entry point with a temp state dir, a bounded lib pin, and no ambient seam leakage.
run_pass() {
    local sd="$1"; shift
    local -a envs=()
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
    [ "${1:-}" = "--" ] && shift
    env -u DISK_REAPER_SKIP_ALERT_AFTER -u DISK_REAPER_CADENCE \
        -u DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB -u DISK_REAPER_TMPFS_ROOT \
        DISK_REAPER_STATE_DIR="$sd" BOUNDED_LIB="$BOUNDED_LIB" "${envs[@]}" \
        bash "$REAPER" "$@"
}

# ── fixtures ─────────────────────────────────────────────────────────────────────────────────────

# A LIVE holder: a real process whose pid + `lstart` fence match what the lock records, so
# `holder_verdict` reads it as alive and the tick records a SKIP instead of breaking the lock.
HOLDER=""
start_holder() {
    sleep 600 &
    HOLDER=$!
    HOLDER_LSTART="$(LC_ALL=C ps -o lstart= -p "$HOLDER" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
}
stop_holder() { [ -n "$HOLDER" ] && kill "$HOLDER" 2>/dev/null; HOLDER=""; }

# mk_live_lock <state-dir> — a lock dir whose token names the live holder above.
mk_live_lock() {
    mkdir -p "$1/disk-reaper.lock" || return 1
    printf 'pid=%s started=%s lstart=%s\n' "$HOLDER" "$(date +%s)" "$HOLDER_LSTART" >"$1/disk-reaper.lock/token"
}

# ── A. P0-1: the lock owner's uid is readable where `stat -c` does not exist ────────────────────
# ⛔ THE DEFECT THIS PINS IS NOT A LINT FINDING. `stat -c '%u'` returned NOTHING on macOS, so
# `_lock_uid` was empty, the `[ -n "$_lock_uid" ]` arm was skipped and the whole `sudo -n` escalation
# was silently Linux-only — on the flavour whose launchd unit the installer also ships. The rows below
# run the entry point with a BSD-SHAPED `stat` (`-f %fmt` answers, `-c` is an ILLEGAL OPTION, exactly
# as macOS behaves) and assert the escalation arm is REACHED and the owner uid is NAMED.
printf '\n── A. P0-1 — the owner uid is read on a BSD-stat box (D3 is not Linux-only) ──\n'

REAL_STAT="$(command -v stat)"
mkdir -p "$T/bsd/bin"
cat >"$T/bsd/bin/stat" <<SHIM
#!/usr/bin/env bash
# BSD \`stat\` SHAPE: \`-f <fmt> <file>\` answers, \`-c\` is an illegal option. This is what macOS does,
# and it is the reason a bare \`stat -c '%u'\` made D3 inert there.
# STAT_SHIM_UID lets a row simulate the CROSS-UID lock measured on pi-cell-3 (a root cache pass's lock
# that a cmux hourly pass can never write into) without needing a second uid on the test host.
fmt="\${1:-}"; shift || true
case "\$fmt" in
  -f) fmt="\${1:-}"; shift || true; f="\${1:-}"
      case "\$fmt" in
        %u) if [ -n "\${STAT_SHIM_UID:-}" ]; then printf '%s\n' "\$STAT_SHIM_UID"; exit 0; fi
            exec "$REAL_STAT" -c %u "\$f" ;;
        %m) exec "$REAL_STAT" -c %Y "\$f" ;;
        *)  exit 1 ;;
      esac ;;
  *)  printf 'stat: illegal option -- %s\n' "\${fmt#-}" >&2; exit 1 ;;
esac
SHIM
chmod +x "$T/bsd/bin/stat"
printf 'x\n' >"$T/uid-probe"

# A1 — the shim really IS BSD-shaped (an unapplied mutation is not a control).
#
# ⛔ THIS ROW IS THE SEAM `#4377` ROUND 3 CLOSED, AND IT IS NOT A COSMETIC EDIT (agent-infra#4377).
# Its first version probed `stat -c %u` and expected failure. The ASSERTION was right; the SPELLING was
# the trap the production fix had just removed — re-introduced in the very file written to validate that
# fix, where the portability gate refused it (`stat-c-gnu: baseline=0 live=1`, i.e. a brand-new rule in a
# brand-new file, so no grandfathering could absorb it). A negative control does NOT need the GNU form:
# prove (i) `stat` on this PATH IS the shim, and (ii) the shim rejects `-c`. Together they entail exactly
# what the original row asserted, and neither needs a GNU-only option — so this file cannot seed the next
# trap. The shim is addressed by PATH, never a second time by a bare `stat -c`.
STAT_ON_PATH="$(PATH="$T/bsd/bin:$PATH" command -v stat)"
assert_eq "$STAT_ON_PATH" "$T/bsd/bin/stat" \
    "A1 \`stat\` on the fake PATH resolves to the BSD shim (the rows below cannot be a real GNU stat)"
if "$T/bsd/bin/stat" -c %u "$T/uid-probe" >/dev/null 2>&1; then
    bad "A1 the BSD stat shim still accepts -c — the rows below would prove nothing"
else
    ok "A1 the BSD stat shim rejects -c (macOS behaviour reproduced)"
fi

# A2 — box_uid_owner answers through the `stat -f` arm, on the darwin branch, with the shim in force.
#      This is the helper the review asked for; before it, the uid was simply empty here.
UID_OUT="$(BOX_OS=darwin PATH="$T/bsd/bin:$PATH" bash -c '
    . "$1" >/dev/null 2>&1
    box_uid_owner "$2" || printf "UNREADABLE"
' _ "$HERE/lib/box.sh" "$T/uid-probe" 2>&1)"
assert_eq "$UID_OUT" "$(id -u)" "A2 box_uid_owner resolves the owner uid through BSD stat -f (darwin branch)"
UID_MECH="$(BOX_OS=darwin PATH="$T/bsd/bin:$PATH" bash -c '
    . "$1" >/dev/null 2>&1
    box_uid_owner "$2" >/dev/null; printf "%s" "$BOX_UID_MECH"
' _ "$HERE/lib/box.sh" "$T/uid-probe" 2>&1)"
assert_eq "$UID_MECH" "stat-f" "A2 … and it reports WHICH mechanism answered (provenance, not a guess)"

# A3 — the ENTRY POINT reaches the escalation on that box, on the CROSS-UID layout the D3 work exists
#      for. A stale lock that `rm -rf` cannot remove (a 0500 subdirectory inside it) puts the pass on
#      the D3 path; `sudo` is a recorder so nothing is ever elevated, and the stat shim answers a
#      FOREIGN uid so the cross-uid arm is the one exercised. Before the fix the uid was empty here,
#      the arm was SKIPPED entirely, and the line said `owner uid=?`.
mkdir -p "$T/a3/bin"
cat >"$T/a3/bin/sudo" <<'FAKESUDO'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_SUDO_LOG"
exit 1   # `sudo -n` with no cached credential: refuses, which is the realistic outcome under test
FAKESUDO
chmod +x "$T/a3/bin/sudo"
mkdir -p "$T/a3/state" "$T/a3/state2"
A3_SD="$T/a3/state"
mk_unremovable_lock() {   # <state-dir>
    local lk="$1/disk-reaper.lock"
    mkdir -p "$lk/junk"
    printf 'pid=%s started=%s lstart=%s\n' 999999 1 "Sun Jan  1 00:00:00 1978" >"$lk/token"
    : >"$lk/junk/held"
    chmod 500 "$lk/junk"                      # unremovable child => `rm -rf` leaves the lock behind
    touch -t 202001010000 "$lk" 2>/dev/null || true   # age it past a 0s stale bound
}
A3_LOCK="$A3_SD/disk-reaper.lock"
mk_unremovable_lock "$A3_SD"
# ⛔ THE CLASS CANNOT RUN EVEN IF THE LOCK WERE SOMEHOW TAKEN: the delegate is deliberately absent, so
# this pass fails closed (exit 3) in milliseconds and never walks a real filesystem. A suite that
# scanned the box it runs on would be a hazard, not a test.
A3_LOG="$T/a3/sudo.log"
A3_OUT="$(FAKE_SUDO_LOG="$A3_LOG" \
          STAT_SHIM_UID=4242 \
          DISK_REAPER_LOCK_STALE_SECONDS=0 \
          RUNNER_CACHE_REAPER=/nonexistent/reap-runner-cache.sh \
          DISK_REAPER_REPOS="$T/a3/norepo" \
          BOX_OS=darwin \
          PATH="$T/a3/bin:$T/bsd/bin:$PATH" \
          run_pass "$A3_SD" DISK_REAPER_LOCK_WAIT_SECONDS=0 -- --dry-run --only runner-cache 2>&1)"; A3_RC=$?
A3_LOG_TEXT="$(cat "$A3_LOG" 2>/dev/null || true)"
assert_eq "$A3_RC" "4" "A3 the pass refuses (exit 4) when the stale lock cannot be removed"
assert_contains "$A3_LOG_TEXT" "rm -rf" \
    "A3 the 'sudo -n rm -rf' ESCALATION was attempted on a BSD-stat box (it was skipped before the fix)"
assert_contains "$A3_OUT" "owned by uid 4242" \
    "A3 the journal NAMES the foreign owner uid read through BSD stat -f (the cross-uid case pi-cell-3 measured)"
assert_contains "$A3_OUT" "Escalating 'sudo -n rm -rf'" \
    "A3 … and names the escalation, rather than printing an empty-uid line"
assert_missing "$A3_OUT" "owner uid=?" \
    "A3 the old 'owner uid=?' line — the signature of an unanswered read — is gone"
# The lock SURVIVED (that is why the pass exited 4), so the unremovable fixture was really in force.
[ -e "$A3_LOCK" ] && ok "A3 the fixture really made the lock unremovable (rm -rf failed)" \
                  || bad "A3 the lock was removed after all — this row proved nothing"
chmod -R u+rwX "$A3_LOCK" 2>/dev/null || true

# A4 — the escalation is NOT conditioned on the uid differing. A lock THIS pass owns that still cannot
#      be removed is the "unexplained EACCES" case, and it must escalate too: the pre-fix gate
#      (`[ -n "$_lock_uid" ] && uid != owner`) made an unreadable uid mean NO REPAIR AT ALL.
mk_unremovable_lock "$T/a3/state2"
A4_LOG="$T/a3/sudo2.log"
A4_OUT="$(FAKE_SUDO_LOG="$A4_LOG" \
          DISK_REAPER_LOCK_STALE_SECONDS=0 \
          RUNNER_CACHE_REAPER=/nonexistent/reap-runner-cache.sh \
          DISK_REAPER_REPOS="$T/a3/norepo" \
          BOX_OS=darwin \
          PATH="$T/a3/bin:$T/bsd/bin:$PATH" \
          run_pass "$T/a3/state2" DISK_REAPER_LOCK_WAIT_SECONDS=0 -- --dry-run --only runner-cache 2>&1)"; A4_RC=$?
assert_eq "$A4_RC" "4" "A4 a lock this pass OWNS and still cannot remove also refuses (exit 4)"
assert_contains "$(cat "$A4_LOG" 2>/dev/null || true)" "rm -rf" \
    "A4 … and escalates anyway — the escalation is gated on the lock SURVIVING, not on the uid differing"
assert_contains "$A4_OUT" "owned by this pass" \
    "A4 … while naming the real relationship (same uid), so a reader is not told it is cross-uid"

# ── B. P1-1: the streak is per cadence, and a slow CACHE pass must not redden the cache unit ────
# ⛔ THE MEASURED FALSE ALARM. One counter shared by both units meant `SKIP_ALERT_AFTER=3` was 30
# minutes on the 10-minute unit while the log asserted three hours, AND a single legitimate cache pass
# (bounded by CLASS_TIMEOUT=1800 s = 3 of its own ticks) produced skips 1,2,3 → exit 8 → the unit RED
# while it was doing exactly the work it exists for. Both consequences are pinned here: 3 consecutive
# HOURLY skips must redden; 3 consecutive CACHE skips must not.
printf '\n── B. P1-1 — per-cadence streak; three CACHE skips are not three hours ──\n'
start_holder
SB="$T/b/state"; mkdir -p "$SB"; mk_live_lock "$SB"

B_HOURLY=""
for i in 1 2 3; do
    B_HOURLY="$(run_pass "$SB" DISK_REAPER_LOCK_WAIT_SECONDS=0 -- --dry-run --repo "$HERE/.." >/dev/null 2>&1; echo $?)"
done
assert_eq "$B_HOURLY" "8" "B three consecutive HOURLY skips exit 8 (the first skip is the day the work stopped)"

B_CACHE=""
for i in 1 2 3; do
    B_CACHE="$(run_pass "$SB" DISK_REAPER_LOCK_WAIT_SECONDS=0 -- --dry-run --size-trigger >/dev/null 2>&1; echo $?)"
done
assert_eq "$B_CACHE" "6" "B three consecutive CACHE skips stay 6 — one slow cache pass (3 of its own ticks) is not a sustained failure"
# ⛔ MUTATION TARGET: a shared counter/threshold. With ONE file the 3 hourly skips would already have
# pushed it to 6, and the first cache tick would exit 8 here.
assert_eq "$(cat "$SB/disk-reaper-skipped-streak.cache" 2>/dev/null | sed -n 's/^skips=\([0-9]*\).*/\1/p')" "3" \
    "B the CACHE counter is its own file and counted only its own ticks"
assert_eq "$(cat "$SB/disk-reaper-skipped-streak.hourly" 2>/dev/null | sed -n 's/^skips=\([0-9]*\).*/\1/p')" "3" \
    "B … and the HOURLY counter was not advanced by the cache ticks"
assert_contains "$(cat "$SB/disk-reaper-skipped-streak.cache" 2>/dev/null)" "cadence=cache" \
    "B the streak file names the cadence it belongs to, so a reader cannot attribute it to the other unit"

# B4 — a pass that RAN clears its OWN cadence only (a delegate success must not wipe the other counter).
SB2="$T/b2/state"; mkdir -p "$SB2"
printf 'skips=7\n' >"$SB2/disk-reaper-skipped-streak.hourly"
printf 'skips=7\n' >"$SB2/disk-reaper-skipped-streak.cache"
run_pass "$SB2" DISK_REAPER_LOCK_WAIT_SECONDS=0 -- --dry-run --repo "$HERE/.." --only uv >/dev/null 2>&1
assert_eq "$(sed -n 's/^skips=\([0-9]*\).*/\1/p' "$SB2/disk-reaper-skipped-streak.hourly" 2>/dev/null)" "0" \
    "B4 a pass that RAN clears the hourly streak"
assert_eq "$(sed -n 's/^skips=\([0-9]*\).*/\1/p' "$SB2/disk-reaper-skipped-streak.cache" 2>/dev/null)" "7" \
    "B4 … and does NOT clear the other cadence's (the two units never share a counter)"

# ── C. P1-2a: the escalation, pinned by an explicit threshold (kills M1) ───────────────────────
# ⛔ MUTATION M1: `exit 8` → `exit 0` in record_skip. This row is the one that must go RED.
printf '\n── C. P1-2a — exit 8 after SKIP_ALERT_AFTER consecutive skips (kills M1) ──\n'
SC="$T/c/state"; mkdir -p "$SC"; mk_live_lock "$SC"
C_RCS=""
for i in 1 2 3 4; do
    C_RCS="$C_RCS$(run_pass "$SC" DISK_REAPER_LOCK_WAIT_SECONDS=0 DISK_REAPER_SKIP_ALERT_AFTER=3 -- --dry-run --repo "$HERE/.." >/dev/null 2>&1; echo $?) "
done
assert_eq "$C_RCS" "6 6 8 8 " "C with SKIP_ALERT_AFTER=3 the 1st and 2nd skips are 6, the 3rd and later are 8"
# ⛔ A THRESHOLD OF 1 IS A THRESHOLD TOO, and it is the seam a unit would actually set on a box where
# one missed hour matters. It must escalate on the FIRST skip, not be ignored.
SD1="$T/c1/state"; mkdir -p "$SD1"; mk_live_lock "$SD1"
assert_eq "$(run_pass "$SD1" DISK_REAPER_LOCK_WAIT_SECONDS=0 DISK_REAPER_SKIP_ALERT_AFTER=1 -- --dry-run --repo "$HERE/.." >/dev/null 2>&1; echo $?)" "8" \
    "C SKIP_ALERT_AFTER=1 escalates on the FIRST skip"
# ⛔ 0 IS REFUSED, NOT SILENTLY ACCEPTED: `_streak >= 0` is true immediately, so 0 means "every busy
# box is red". It is a startup refusal (exit 3), which is the only safe reading of the dial.
SD0="$T/c0/state"; mkdir -p "$SD0"
assert_eq "$(run_pass "$SD0" DISK_REAPER_LOCK_WAIT_SECONDS=0 DISK_REAPER_SKIP_ALERT_AFTER=0 -- --dry-run --repo "$HERE/.." >/dev/null 2>&1; echo $?)" "3" \
    "C SKIP_ALERT_AFTER=0 is REFUSED at startup (it would redden a healthy box on the first overlap)"
# The exit-8 log line must carry the interval it claims, in the right unit for the cadence.
SE="$T/e/state"; mkdir -p "$SE"; mk_live_lock "$SE"
for i in 1 2; do run_pass "$SE" DISK_REAPER_LOCK_WAIT_SECONDS=0 DISK_REAPER_SKIP_ALERT_AFTER=3 -- --dry-run --repo "$HERE/.." >/dev/null 2>&1; done
E_OUT="$(run_pass "$SE" DISK_REAPER_LOCK_WAIT_SECONDS=0 DISK_REAPER_SKIP_ALERT_AFTER=3 -- --dry-run --repo "$HERE/.." 2>&1)"
assert_contains "$E_OUT" "10800s" "C the exit-8 line states the 3-hour span it means (3 hourly ticks)"
assert_contains "$E_OUT" "consecutive hourly ticks" "C … and names the cadence the count belongs to"
stop_holder

# ── D. P1-2b + P2-1: the derived trigger is CLEARABLE on a small filesystem (kills M2) ─────────
# ⛔ MUTATION M2: restore the fixed 40960 MB trigger. This row is the one that must go RED.
# The stub reports a 2000 MB filesystem with 1024 MB free. The derived trigger is
# `max(4096 floor, 8% of 2000 = 160) = 4096` — which ALREADY exceeds the capacity, so P2-1's clamp
# reduces it to half the capacity (1000 MB). At 1024 MB free the trigger therefore CLEARS, and the pass
# does not run a class. With the old fixed 40960 the same box would fire on EVERY tick forever, and
# with the pre-P2-1 floor-of-4096 it would fire here too — so ONE row kills both mutations.
printf '\n── D. P1-2b + P2-1 — the trigger clears below the old fixed 40960 (kills M2) ──\n'
mkdir -p "$T/d"
cat >"$T/d/df" <<'FAKEDF'
#!/usr/bin/env bash
# df -Pk <path> : 2000 MB total, 1024 MB available. Columns: $1 fs, $2 total-kB, $3 used, $4 avail.
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fixture 2048000 1048576 1048576 51%% /\n'
FAKEDF
chmod +x "$T/d/df"
SD="$T/d/state"; mkdir -p "$SD"
# ⛔ THE DELEGATE IS DELIBERATELY ABSENT AND THE GLOBS ARE FIXTURES. A mutation (M2) makes this pass
# FIRE, and a firing pass with the ambient globs would scan this host's real sinks — a suite must never
# do that. Pinned, a firing pass fails closed in milliseconds, so the mutation reddens the row instead
# of hanging it. `timeout` is the backstop for the same reason.
D_OUT="$(run_pass "$SD" DF_BIN="$T/d/df" \
          RUNNER_CACHE_REAPER=/nonexistent/reap-runner-cache.sh \
          DISK_REAPER_RUNNER_CACHE_GLOBS="$T/d/none/*" \
          DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS="$T/d/none" \
          -- --dry-run --size-trigger 2>&1)"; D_RC=$?
assert_contains "$D_OUT" "threshold_mb=1000" \
    "D the derived trigger on a 2000 MB filesystem is CLAMPED to 1000 MB (half the capacity), not the 4096 floor"
assert_contains "$D_OUT" "fired=no" \
    "D … so a box with 1024 MB free is ABOVE it and the fast pass does NOT fire (M2: the fixed 40960 would fire)"
assert_eq "$D_RC" "0" "D a not-fired size-trigger pass exits 0 without running a class"
assert_missing "$D_OUT" "threshold_mb=40960" "D the old fixed 40960 trigger is really gone"

# D2 — the clamp cannot swallow the whole filesystem, and cannot turn a FAILED capacity read into
# "never fire" (the fail-open direction). A 300 MB tmpfs: 8% = 24 → floor 4096 → clamp → 150 MB.
# The stub reports 200 MB free so the pass does NOT fire — a firing pass would run the class against
# this host's real sinks, which a suite must never do.
SD2="$T/d2/state"; mkdir -p "$SD2"
cat >"$T/d/smalldf" <<'FAKEDF'
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fixture 307200 102400 204800 33%% /\n'
FAKEDF
chmod +x "$T/d/smalldf"
D2_OUT="$(run_pass "$SD2" DF_BIN="$T/d/smalldf" \
           RUNNER_CACHE_REAPER=/nonexistent/reap-runner-cache.sh \
           DISK_REAPER_RUNNER_CACHE_GLOBS="$T/d/none/*" \
           DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS="$T/d/none" \
           -- --dry-run --size-trigger 2>&1)"
assert_contains "$D2_OUT" "threshold_mb=150" \
    "D2 a 300 MB filesystem gets a 150 MB trigger — strictly BELOW its capacity, so it is attainable"

# D3 — an explicit operator MB still wins outright (the derivation must not overwrite a dial).
SD3="$T/d3/state"; mkdir -p "$SD3"
D3_OUT="$(run_pass "$SD3" DF_BIN="$T/d/df" DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=7 \
           RUNNER_CACHE_REAPER=/nonexistent/reap-runner-cache.sh \
           DISK_REAPER_RUNNER_CACHE_GLOBS="$T/d/none/*" \
           DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS="$T/d/none" \
           -- --dry-run --size-trigger 2>&1)"
assert_contains "$D3_OUT" "threshold_mb=7" "D3 an explicit DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB is used verbatim"

# D4 — P2-2: the delegate's two gates are derived per SINK, not once from the state dir. The state dir
# is on the 2000 MB fixture; the install globs resolve to the (different) small one. This asserts the
# two numbers are DERIVED INDEPENDENTLY rather than both copied from $STATE_DIR.
SD4="$T/d4/state"; mkdir -p "$SD4"
INST4="$T/d4/inst/gh-runner"; mkdir -p "$INST4/bin" "$INST4/.cache/uv" "$INST4/_work/_temp" "$INST4/_diag"
: >"$INST4/bin/Runner.Listener"
cat >"$T/d4/mixdf" <<'FAKEDF'
#!/usr/bin/env bash
# Two different filesystems depending on the path asked about: the install farm is tiny, the state dir
# is not. That is the layout the review's P2-2 names ("the sinks and STATE_DIR on different mounts").
case "${2:-}" in
  *inst*) printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'; printf 'fixture 307200 102400 102400 33%% /\n' ;;
  *)      printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'; printf 'fixture 2048000 1048576 1048576 51%% /\n' ;;
esac
FAKEDF
chmod +x "$T/d4/mixdf"
D4_OUT="$(run_pass "$SD4" DF_BIN="$T/d4/mixdf" \
          DISK_REAPER_RUNNER_CACHE_GLOBS="$T/d4/inst/*" \
          DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS="$T/d4/shared" \
          -- --dry-run --only runner-cache 2>&1)"
D4_INST="$(printf '%s' "$D4_OUT" | sed -n 's/.*install_trigger_free_mb=\([0-9]*\).*/\1/p' | head -1)"
D4_SHARED="$(printf '%s' "$D4_OUT" | sed -n 's/.*shared_trigger_free_mb=\([0-9]*\).*/\1/p' | head -1)"
if [ -n "$D4_INST" ] && [ -n "$D4_SHARED" ] && [ "$D4_INST" != "$D4_SHARED" ]; then
    ok "D4 the delegate's install and shared gates are derived from THEIR OWN filesystems (install=${D4_INST}, shared=${D4_SHARED})"
else
    bad "D4 the two delegate gates were not derived per sink (install='${D4_INST}' shared='${D4_SHARED}') — a single number copied from \$STATE_DIR is the P2-2 defect"
fi

# ── summary ─────────────────────────────────────────────────────────────────────────────────────
printf '\n'
if [ "$FAIL" -gt 0 ]; then
    printf '❌ %d failure(s), %d pass(es)\n' "$FAIL" "$PASS"
    exit 1
fi
printf '✅ all %d assertion(s) passed\n' "$PASS"
exit 0
