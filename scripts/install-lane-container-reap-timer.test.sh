#!/usr/bin/env bash
# install-lane-container-reap-timer.test.sh — self-check for
# scripts/install-lane-container-reap-timer.sh and the three artifacts it renders (agent-infra#3372).
#
# Run: bash scripts/install-lane-container-reap-timer.test.sh    (exits 0 when every assertion passes)
#
# ⛔ WHY THIS FILE EXISTS. The installer renders an ARMED deletion schedule (the pass runs `docker rm -f`),
# so what is worth pinning is what decides whether it fires and what it is pointed at:
#   · `--dry-run` writes NOTHING (a "preview" that armed a box would be the worst kind of false PASS);
#   · the rendered unit/plist exports the DERIVED home, not the installing shell's, and the pass, repo,
#     state dir and pinned helpers it names are the ones resolved on this box;
#   · the arming decision is readable in the ARTIFACT (`--apply` by default, `--dry-run` after the
#     reversible disarm) rather than implied by the installer's prose;
#   · a fresh install reads `status=never` as benign, while a record that FAILED or went STALE does not;
#   · every fail-closed refusal actually refuses, and the synthetic-HOME guard refuses WITHOUT calling
#     launchctl (#446). Its message is its own, deliberately: pi-bootstrap's no-nesting suite counts the
#     sibling installer's sentence, so reusing it would double that tally.
#
# Hermetic: HOME, CELL_HOME, the checkout, the two install dirs and BOTH scheduler CLIs are files under
# one mktemp fixture. No systemctl, no launchctl, no sudo, no docker, nothing written outside the fixture
# (the fixture is removed on exit, including the failure path).
#
# ⛔ Coarse-grained on purpose (AGENTS.md): one assertion per behaviour, never per log line, key order or
# mock call count. The scheduler shims RECORD what they were asked to do, so "the installer said it armed
# it" is checked against the call the scheduler received.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
INSTALLER="$HERE/install-lane-container-reap-timer.sh"
[ -f "$INSTALLER" ] || { echo "missing $INSTALLER"; exit 1; }
for tpl in "$REPO/templates/systemd/eldato-lane-container-reap.service" \
           "$REPO/templates/systemd/eldato-lane-container-reap.timer" \
           "$REPO/templates/launchd/container-reap/com.eldato.lane-container-reap.plist"; do
    [ -f "$tpl" ] || { echo "missing template $tpl"; exit 1; }
done

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
assert_eq()       { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', expected '$2')"; fi; }
assert_contains() { case "${1:-}" in *"$2"*) ok "$3" ;; *) bad "$3 (missing: $2)"; printf '%s\n' "${1:-}" | sed 's/^/    /' >&2 ;; esac; }
assert_absent()   { case "${1:-}" in *"$2"*) bad "$3 (found: $2)"; printf '%s\n' "${1:-}" | sed 's/^/    /' >&2 ;; *) ok "$3" ;; esac; }
assert_file()     { if [ -e "$1" ]; then ok "$2"; else bad "$2 (missing: $1)"; fi; }
assert_no_file()  { if [ -e "$1" ]; then bad "$2 (present: $1)"; else ok "$2"; fi; }

FX="$(mktemp -d "${TMPDIR:-/tmp}/lcrt.XXXXXX")" || exit 1
cleanup() { rm -rf "$FX"; }
trap cleanup EXIT
# ⛔ A FIXTURE PATH THAT DOES NOT LOOK LIKE `mktemp`'s OWN SHAPE (`/tmp/tmp.??????`): the installer refuses
# a unit rendered from transient scratch, and a fixture shaped like scratch would make every arm trip the
# real guard instead of the one under test.
case "$FX" in *'/tmp/tmp.'*) echo "fixture $FX looks like transient scratch — refusing to run"; exit 1 ;; esac

BIN="$FX/bin"
mkdir -p "$BIN" "$FX/units" "$FX/LaunchAgents" "$FX/home" "$FX/cell-home" "$FX/scripts/lib" "$FX/pathtools" \
         "$FX/real-home"
git init -q "$FX/checkout" >/dev/null 2>&1 || { echo "fixture: cannot create a git checkout"; exit 1; }
: >"$FX/scripts/lane-container-reap.sh"
: >"$FX/scripts/lib/bounded.sh"
: >"$FX/scripts/repo-slug.sh"
: >"$FX/tcc-launcher.py"
: >"$FX/lc-state"

# The real login home the synthetic-HOME guard compares against, answered by a `dscl` shim so the guard is
# exercised on any host: a Linux CI has no dscl, and a Mac's would answer the truth about the box running
# the suite rather than about the fixture.
cat >"$FX/pathtools/dscl" <<'SHIM'
#!/usr/bin/env bash
printf 'NFSHomeDirectory: %s\n' "${SHIM_REAL_HOME:?}"
SHIM
cat >"$FX/pathtools/launchctl" <<'SHIM'
#!/usr/bin/env bash
printf 'launchctl %s\n' "$*" >>"${SHIM_LOG:?}"
SHIM
chmod +x "$FX/pathtools/dscl" "$FX/pathtools/launchctl"

# ── scheduler shims: they RECORD every call, so what the installer SAID is checked against what the
#    scheduler was actually asked to do ────────────────────────────────────────────────────────────
cat >"$BIN/systemctl" <<'SHIM'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"${SHIM_LOG:?}"
case "$*" in
  *LastTriggerUSec*)       printf '%s\n' "${SHIM_LAST_FIRE:-}" ;;
  *ExecMainExitTimestamp*) printf '%s\n' "${SHIM_EXEC_TS:-}" ;;
  *ExecMainStatus*)        printf '%s\n' "${SHIM_EXEC_MAIN:-0}" ;;
  *is-enabled*)            printf '%s\n' "${SHIM_IS_ENABLED:-enabled}" ;;
  *is-active*)             printf '%s\n' "${SHIM_IS_ACTIVE:-active}" ;;
  *list-timers*)           printf 'Mon 2026-12-01 00:30:00 UTC 1h left Sun 2026-12-01 00:00:00 UTC 30min ago eldato-lane-container-reap.timer eldato-lane-container-reap.service\n' ;;
esac
exit "${SHIM_RC:-0}"
SHIM
cat >"$BIN/launchctl" <<'SHIM'
#!/usr/bin/env bash
printf 'launchctl %s\n' "$*" >>"${SHIM_LOG:?}"
case "$1" in
  list)
    printf 'PID\tStatus\tLabel\n'
    [ -s "${LC_STATE:?}" ] || exit 0
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      printf '%s\t%s\t%s\n' '-' "${SHIM_LAST_RUN:-0}" "$l"
    done <"$LC_STATE"
    exit 0 ;;
  bootstrap) printf '%s\n' "$(basename "${3:-x}" .plist)" >>"$LC_STATE" ;;
  load)      printf '%s\n' "$(basename "${2:-x}" .plist)" >>"$LC_STATE" ;;
  bootout|unload) : >"$LC_STATE" ;;
esac
exit 0
SHIM
chmod +x "$BIN/systemctl" "$BIN/launchctl"

# Per-arm overrides. ⛔ These are SHELL variables read by RUN's expansions, not entries in EXTRA_ENV: an
# `ICELL=…` passed through `env` would reach the installer as an unrelated variable named ICELL, and the
# arm would silently grade the default home instead of the one it meant to test.
IHOME=""; ICELL=""; IREPO=""; IREAPER=""; IAGENTS=""; ILAUNCHCTL=""
# ⛔ `IOMIT_REPO=1` IS HOW A STANDALONE RUNNER HOST IS EXPRESSED (agent-infra#4435): the mode must work
# with NO checkout named at all, so the arm has to be able to leave `LANE_CONTAINER_REPO` out instead of
# pointing it at a fixture checkout that would hide the very branch under test.
IOMIT_REPO=0
unset IUNITS
EXTRA_ENV=()
reset_overrides() { IHOME=""; ICELL=""; IREPO=""; IREAPER=""; IAGENTS=""; ILAUNCHCTL=""; IOMIT_REPO=0; unset IUNITS; EXTRA_ENV=(); }

OUT=""; RC=0
RUN() { # <installer args...>
    : >"$FX/shim.log"
    local repo_arg="LANE_CONTAINER_REPO=${IREPO:-$FX/checkout}"
    [ "$IOMIT_REPO" = 1 ] && repo_arg="LANE_CONTAINER_REPO="
    OUT="$(env -u ELDATO_PLATFORM -u ELDATO_ALLOW_TEST_HOME -u LANE_CONTAINER_REPO -u LANE_CONTAINER_REAPER \
        -u SYSTEMD_UNIT_DIR -u LANE_CONTAINER_STATE_DIR -u LANE_CONTAINER_STATUS -u BOUNDED_LIB \
        -u TORTOISE_REPO -u TORTOISE_HOME -u WORKDIR -u REPO -u ELDATO_LAUNCHER -u ELDATO_LAUNCHER_PY \
        -u LANE_CONTAINER_REPO_SLUG_LIB -u LANE_CONTAINER_CI_ONLY -u REAP_CI_CLOCK_MARGIN_S \
        HOME="${IHOME:-$FX/home}" \
        CELL_HOME="${ICELL:-$FX/cell-home}" \
        LANE_CONTAINER_REAPER="${IREAPER:-$FX/scripts/lane-container-reap.sh}" \
        "$repo_arg" \
        TEMPLATES_DIR="$REPO/templates/systemd" \
        LAUNCHD_TEMPLATES_DIR="$REPO/templates/launchd/container-reap" \
        SYSTEMD_UNIT_DIR="${IUNITS-$FX/units}" \
        LAUNCHD_AGENTS_DIR="${IAGENTS:-$FX/LaunchAgents}" \
        SYSTEMCTL="$BIN/systemctl" \
        LAUNCHCTL="${ILAUNCHCTL:-$BIN/launchctl}" \
        LC_STATE="$FX/lc-state" \
        SHIM_LOG="$FX/shim.log" \
        SHIM_REAL_HOME="$FX/real-home" \
        SUDO= \
        ${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"} \
        bash "$INSTALLER" "$@" 2>&1)"; RC=$?
}

# ⛔ READ THE PLIST BACK THE WAY launchd WILL: a parse, not a grep. A rendered plist that does not parse is
# not installed at all, so an arm that greps for a key would pass over a file launchd rejects.
plist_get() { # <plist> <key> [env|top]
    python3 - "$1" "$2" "${3:-env}" <<'PY'
import sys, plistlib
try:
    d = plistlib.load(open(sys.argv[1], "rb"))
except Exception:
    sys.exit(0)
v = d.get(sys.argv[2]) if sys.argv[3] == "top" else (d.get("EnvironmentVariables") or {}).get(sys.argv[2])
if isinstance(v, bool):
    print("true" if v else "false")
elif isinstance(v, (str, int)):
    print(v)
elif isinstance(v, list):
    print(" ".join(v))
PY
}

STATE="$FX/cell-home/.pi/agent/state"
STATUS="$STATE/lane-container-reap.status"
write_record() { # <epoch> <rc>
    mkdir -p "$STATE"
    {
        printf 'epoch=%s\n' "$1"
        printf 'at=2026-12-11T00:00:00Z\n'
        printf 'rc=%s\n' "$2"
        if [ "$2" = 0 ]; then printf 'ok=1\n'; else printf 'ok=0\n'; fi
        printf 'mode=apply\n'
        printf 'repo=%s\n' "$FX/checkout"
        printf 'candidates=2\nremoved=1\nkept=1\nabstained=0\nfailed=0\nwatchdog=external\ndetail=ok\n'
    } >"$STATUS"
}

# ══ T1: `--dry-run` is a PREVIEW — it writes nothing and calls no scheduler ═══════════════════════════
echo "== T1: --dry-run renders and prints, and touches nothing =="
reset_overrides; RUN --dry-run
assert_eq "$RC" 0 "T1 --dry-run exits 0"
assert_contains "$OUT" "ExecStart=/bin/bash $FX/scripts/lane-container-reap.sh --apply" \
    "T1 the preview shows an ARMED ExecStart (the arming lives in the artifact)"
assert_eq "$(cat "$FX/shim.log")" "" "T1 no scheduler was called"
assert_no_file "$FX/units/eldato-lane-container-reap.service" "T1 no service unit was written"
assert_no_file "$FX/units/eldato-lane-container-reap.timer" "T1 no timer was written"
assert_no_file "$STATE" "T1 the state dir was not created (the preview must not write)"

# ══ T2: Linux systemd lifecycle, with CELL_HOME != $HOME ══════════════════════════════════════════════
echo "== T2: systemd install → status → disarm → uninstall, one derived home =="
SVC="$FX/units/eldato-lane-container-reap.service"
TIM="$FX/units/eldato-lane-container-reap.timer"
reset_overrides; RUN --install
assert_eq "$RC" 0 "T2 --install exits 0"
assert_file "$SVC" "T2 the service unit was installed"
assert_file "$TIM" "T2 the timer was installed"
assert_contains "$(cat "$SVC" 2>/dev/null)" "Environment=HOME=$FX/cell-home" \
    "T2 the unit exports the DERIVED home, not the installing shell's ($FX/home)"
assert_contains "$(cat "$SVC" 2>/dev/null)" "Environment=LANE_CONTAINER_STATE_DIR=$FX/cell-home/.pi/agent/state" \
    "T2 …and the state dir is derived from that same home (one unit, one home)"
assert_contains "$(cat "$SVC" 2>/dev/null)" "Environment=O=$FX/cell-home/orchestrator" \
    "T2 …and the orchestrator root too, so the claim-snapshot proof resolves"
assert_contains "$(cat "$SVC" 2>/dev/null)" "Environment=LANE_CONTAINER_REPO=$FX/checkout" \
    "T2 the checkout the pass reads live worktrees from is pinned in the artifact"
assert_contains "$(cat "$SVC" 2>/dev/null)" "Environment=BOUNDED_LIB=$FX/scripts/lib/bounded.sh" \
    "T2 the bounded-execution helper is pinned beside the pass"
assert_contains "$(cat "$SVC" 2>/dev/null)" "Environment=LANE_CONTAINER_REPO_SLUG_LIB=$FX/scripts/repo-slug.sh" \
    "T2 …and so is the repo-slug resolver"
assert_contains "$(cat "$SVC" 2>/dev/null)" "ExecStart=/bin/bash $FX/scripts/lane-container-reap.sh --apply" \
    "T2 a plain install renders the ARMED pass, visibly"
assert_contains "$(cat "$SVC" 2>/dev/null)" "SuccessExitStatus=0 6" \
    "T2 only 0 (ok) and 6 (lock deferred) are green: 3 and 4 stay RED"
assert_contains "$(cat "$SVC" 2>/dev/null)" "TimeoutStartSec=600" "T2 the pass is bounded"
assert_contains "$(cat "$TIM" 2>/dev/null)" "OnCalendar=hourly" "T2 the timer is hourly"
assert_contains "$(cat "$TIM" 2>/dev/null)" "Persistent=true" "T2 a missed tick is caught up"
assert_contains "$(cat "$FX/shim.log")" "enable --now eldato-lane-container-reap.timer" \
    "T2 the timer was ARMED, not merely written"

echo "== T2b: --status is benign on a fresh install, and judges the pass record =="
reset_overrides; RUN --status
assert_eq "$RC" 0 "T2b a fresh install (no record yet) reads green — the first tick has not run"
assert_contains "$OUT" "status=never" "T2b …and it says so rather than pretending a pass happened"
write_record "$(date +%s)" 0
RUN --status
assert_eq "$RC" 0 "T2b a fresh successful record reads green"
assert_contains "$OUT" "pass=ok" "T2b …and the record's own verdict is printed"
write_record "$(date +%s)" 6
RUN --status
assert_eq "$RC" 0 "T2b exit 6 (lock deferred) is a documented-benign pass, not a failure"
write_record "$(date +%s)" 3
RUN --status
assert_eq "$RC" 1 "T2b a fail-closed pass (exit 3) is a FAILURE — the reaper could not see"
write_record "$(( $(date +%s) - 7300 ))" 0
RUN --status
assert_eq "$RC" 1 "T2b a record older than the staleness bound is a FAILURE — the schedule stopped"
rm -f "$STATUS"

# ⛔ A DISARMED INSTALLED UNIT IS NOT GREEN (review rounds 1+2): --report-only/--disarm re-render the
# same artifact with --dry-run, and every later record then says ok=1 / mode=apply. The UNIT is what
# answers "what will the schedule do" — ⛔ and the RECORD's mode= is not that signal: a hand-run
# `lane-container-reap.sh` with no flags is a dry run by design, so it writes mode=dry-run into the
# record of a perfectly armed box. Both directions are pinned, on the installed artifact.
write_record "$(date +%s)" 0
sed -i.bak 's/^mode=apply$/mode=dry-run/' "$STATUS" 2>/dev/null || { mv "$STATUS" "$STATUS.bak"; sed 's/^mode=apply$/mode=dry-run/' "$STATUS.bak" > "$STATUS"; rm -f "$STATUS.bak"; }
RUN --status
assert_eq "$RC" 0 "T2b a hand-run dry-run RECORD beside an ARMED unit is still green"
cp "$SVC" "$SVC.armed"
sed 's/ --apply$/ --dry-run/' "$SVC.armed" > "$SVC"
write_record "$(date +%s)" 0
RUN --status
assert_eq "$RC" 1 "T2b a DISARMED unit is a failure, not pass=ok"
assert_contains "$OUT" 'DISARMED' "T2b …and it says the unit is disarmed"
mv -f "$SVC.armed" "$SVC"
# ⛔ "PRESENT BUT UNREADABLE" IS NOT "ARMED" (review round 3): an absent artifact is refused by the
# installed= check, but a unit that exists and cannot be read was certified as armed — a green on the
# one signal this verb exists to sharpen.
if [ "$(id -u)" != 0 ]; then
    write_record "$(date +%s)" 0
    chmod 000 "$SVC"
    RUN --status
    chmod 644 "$SVC"
    assert_eq "$RC" 1 "T2b an installed unit that cannot be READ is a failure, not 'armed'"
    assert_contains "$OUT" 'cannot be READ' "T2b …and it says the unit is unreadable"
    rm -f "$STATUS"
fi
rm -f "$STATUS.bak"
# ⛔ AND THE FIXTURE IS RESTORED: a record left behind would make the LATER blocks' "no pass has
# completed yet" arms read a record instead of an absent one (measured — T3b red for it).
rm -f "$STATUS"

echo "== T2c: the disarm re-renders the artifact, and --install puts the arming back =="
RUN --report-only
assert_eq "$RC" 0 "T2c --report-only exits 0"
assert_contains "$(cat "$SVC" 2>/dev/null)" "ExecStart=/bin/bash $FX/scripts/lane-container-reap.sh --dry-run" \
    "T2c the disarm is VISIBLE in the unit, not implied by a message"
RUN --install
assert_contains "$(cat "$SVC" 2>/dev/null)" "ExecStart=/bin/bash $FX/scripts/lane-container-reap.sh --apply" \
    "T2c a following --install restores the arming (the disarm is re-rendered, never hand-edited)"
# ⛔ The pass can be armed while the scheduler is not: a timer that is enabled but INACTIVE is not a
# schedule, and certifying it is the inert-enforcer shape in the verb meant to detect it.
EXTRA_ENV=("SHIM_IS_ACTIVE=inactive"); RUN --status
assert_eq "$RC" 1 "T2c an enabled-but-INACTIVE timer fails --status"
EXTRA_ENV=("SHIM_IS_ENABLED=static"); RUN --status
assert_eq "$RC" 1 "T2c a timer that is not 'enabled' (no install target) fails --status"
reset_overrides

echo "== T2d: --uninstall disarms and removes, and proves it =="
RUN --uninstall
assert_eq "$RC" 0 "T2d --uninstall exits 0"
assert_contains "$(cat "$FX/shim.log")" "disable --now eldato-lane-container-reap.timer" "T2d the timer was disarmed"
assert_no_file "$SVC" "T2d the service unit is gone"
assert_no_file "$TIM" "T2d the timer is gone"

# ══ T3: Darwin launchd lifecycle, with a plist that really parses ════════════════════════════════════
echo "== T3: launchd install → status → uninstall, through the checkout's interpreter =="
PLIST="$FX/LaunchAgents/com.eldato.lane-container-reap.plist"
DARWIN_ENV=("ELDATO_PLATFORM=Darwin" "ELDATO_LAUNCHER=$FX/tcc-launcher.py" "ELDATO_LAUNCHER_PY=$(command -v python3)")
reset_overrides; EXTRA_ENV=("${DARWIN_ENV[@]}"); RUN --install
assert_eq "$RC" 0 "T3 a Darwin --install exits 0"
assert_file "$PLIST" "T3 the LaunchAgent plist was installed"
assert_eq "$(plist_get "$PLIST" Label top)" "com.eldato.lane-container-reap" "T3 the label is the sibling spelling"
assert_eq "$(plist_get "$PLIST" HOME env)" "$FX/cell-home" \
    "T3 the plist's EnvironmentVariables HOME is the DERIVED home (a launchd job's only home)"
assert_eq "$(plist_get "$PLIST" LANE_CONTAINER_STATE_DIR env)" "$FX/cell-home/.pi/agent/state" \
    "T3 …and the state dir matches it"
assert_eq "$(plist_get "$PLIST" LANE_CONTAINER_REPO env)" "$FX/checkout" "T3 the checkout is pinned"
assert_eq "$(plist_get "$PLIST" BOUNDED_LIB env)" "$FX/scripts/lib/bounded.sh" "T3 the bounded helper is pinned"
assert_eq "$(plist_get "$PLIST" StartInterval top)" "3600" "T3 the cadence is hourly"
assert_eq "$(plist_get "$PLIST" RunAtLoad top)" "true" "T3 a pass runs at load, so a fresh agent has a record"
assert_eq "$(plist_get "$PLIST" Nice top)" "10" "T3 the job is nice"
assert_eq "$(plist_get "$PLIST" ProcessType top)" "Background" "T3 …and is a background job"
assert_eq "$(plist_get "$PLIST" StandardOutPath top)" "" "T3 no unbounded launchd-captured log (the pass writes its own bounded one)"
assert_eq "$(plist_get "$PLIST" StandardErrorPath top)" "" "T3 …and no captured stderr file either"
ARGV="$(plist_get "$PLIST" ProgramArguments top)"
assert_contains "$ARGV" "$FX/tcc-launcher.py" "T3 the job runs through the TCC launcher (macOS #1311)"
assert_contains "$ARGV" "--script $FX/scripts/lane-container-reap.sh" "T3 …which is handed the pinned pass"
assert_contains "$ARGV" "-- --apply --repo $FX/checkout" "T3 …and the ARMED mode flag plus the pinned repo"
assert_contains "$(cat "$FX/shim.log")" "bootstrap gui/" "T3 the agent was bootstrapped"
assert_contains "$(cat "$FX/shim.log")" "launchctl list" "T3 …and LOADED-ness was re-read, not inferred"

echo "== T3b: --status on the loaded agent, and the disarm renders into the plist =="
RUN --status
assert_eq "$RC" 0 "T3b a loaded agent with no record yet reads green (the first pass has not completed)"
assert_contains "$OUT" "installed=yes" "T3b …and it is reported as installed"
RUN --report-only
assert_eq "$RC" 0 "T3b --report-only exits 0 on Darwin"
assert_contains "$(plist_get "$PLIST" ProgramArguments top)" "--dry-run" \
    "T3b the disarm is rendered INTO the plist's arguments"
assert_absent "$(plist_get "$PLIST" ProgramArguments top)" "--apply" "T3b …and the arming is gone"

echo "== T3c: --uninstall boots the job out and proves the label is gone =="
RUN --uninstall
assert_eq "$RC" 0 "T3c --uninstall exits 0"
assert_contains "$(cat "$FX/shim.log")" "bootout gui/" "T3c the agent was booted out"
assert_no_file "$PLIST" "T3c the plist is gone"
assert_absent "$(cat "$FX/lc-state")" "com.eldato.lane-container-reap" "T3c …and nothing is left loaded"

# ══ T4: FAIL-CLOSED REFUSALS ═════════════════════════════════════════════════════════════════════════
echo "== T4a: the synthetic-HOME guard refuses BEFORE any launchctl call (#446) =="
# Only ONE of the two documented test seams is supplied here, and it is on PATH rather than through
# LAUNCHCTL, so the default-launchctl branch is the one being graded.
reset_overrides
EXTRA_ENV=("${DARWIN_ENV[@]}" "PATH=$FX/pathtools:$PATH"); ILAUNCHCTL="launchctl"
RUN --install
assert_eq "$RC" 1 "T4a a Darwin install under a synthetic HOME is REFUSED"
assert_contains "$OUT" "skipping lane-container-reap launchd install under synthetic HOME" \
    "T4a …with its own message, distinct from the sibling installer's"
assert_absent "$OUT" "refusing to manage launchd jobs" \
    "T4a …and NOT the sibling installer's sentence (pi-bootstrap counts that string)"
assert_absent "$(cat "$FX/shim.log")" "launchctl" "T4a no launchctl call escaped the guard"
assert_no_file "$FX/LaunchAgents/com.eldato.lane-container-reap.plist" "T4a nothing was installed"

echo "== T4b: a missing TCC launcher is a REFUSAL, not a degraded bash job =="
reset_overrides; EXTRA_ENV=("ELDATO_PLATFORM=Darwin" "ELDATO_LAUNCHER=$FX/definitely-not-here.py" \
                            "ELDATO_LAUNCHER_PY=$(command -v python3)")
RUN --install
assert_eq "$RC" 1 "T4b a Darwin install with no TCC launcher is refused"
assert_contains "$OUT" "TCC launcher" "T4b …and names the launcher as the reason"
assert_no_file "$FX/LaunchAgents/com.eldato.lane-container-reap.plist" "T4b nothing was installed"

echo "== T4c: transient scratch space is refused (the unit would exit 127 for ever) =="
reset_overrides; ICELL="/tmp/tmp.lcrt-$$"; IUNITS=""
RUN --install
assert_eq "$RC" 1 "T4c a CELL_HOME under transient scratch is refused"
assert_contains "$OUT" "transient scratch" "T4c …and the refusal says why"
assert_no_file "/tmp/tmp.lcrt-$$" "T4c nothing was created at the refused path"

echo "== T4d: an explicitly pinned but invalid repo is refused, never replaced by a guess =="
reset_overrides; IREPO="$FX/home"
EXTRA_ENV=("TORTOISE_REPO=$FX/checkout")
RUN --install
assert_eq "$RC" 1 "T4d --install refuses an explicitly-set LANE_CONTAINER_REPO that is not a checkout"
assert_contains "$OUT" "not a git checkout" "T4d …and names the pinned value as the fault"
assert_absent "$OUT" "WARNING: ignoring repo candidate" "T4d …without falling through to a candidate that IS valid"
assert_no_file "$FX/units/eldato-lane-container-reap.service" "T4d nothing was installed"

echo "== T4e: an explicitly pinned helper that does not exist is a REFUSAL =="
reset_overrides; EXTRA_ENV=("BOUNDED_LIB=$FX/no-such-bounded.sh")
RUN --install
assert_eq "$RC" 2 "T4e a pinned BOUNDED_LIB that is not a file is refused (rc 2: a configuration fault, not a runtime one)"
assert_contains "$OUT" "BOUNDED_LIB" "T4e …and the refusal names it"

echo "== T5: --ci-only — a STANDALONE RUNNER HOST with no checkout at all (agent-infra#4435) =="
# The defect: `falkordb-6673-*` containers are minted by tortoise CI provisioners on hosts that have no
# orchestrator checkout and no claims snapshot, so the pass could never reap them there (measured: 4 leaked
# 8-9 days on pi-runner). The mode must render a unit that neither names nor resolves a repo, and the
# arming reader must still see --apply in it.
reset_overrides; IOMIT_REPO=1; RUN --ci-only --install
assert_eq "$RC" 0 "T5 --ci-only --install succeeds with NO repo named (rc=$RC)"
assert_contains "$(cat "$SVC" 2>/dev/null)" "ExecStart=/bin/bash $FX/scripts/lane-container-reap.sh --ci-only --apply" \
    "T5 the rendered ExecStart carries BOTH flags, in the one line the arming reader parses"
assert_absent "$(cat "$SVC" 2>/dev/null)" "Environment=LANE_CONTAINER_REPO=" \
    "T5 …and the unit names NO repo (a mode with no repo must not export an empty one)"
assert_absent "$(cat "$SVC" 2>/dev/null)" "LANE_CONTAINER_REPO_SLUG_LIB" \
    "T5 …and does not pin the resolver it never sources"
assert_absent "$(cat "$SVC" 2>/dev/null)" "{{" "T5 …and no placeholder survived the template transform"
assert_contains "$OUT" "scope:  ci-only (no repo)" "T5 the summary says which scope was installed"
RUN --status
assert_eq "$RC" 0 "T5 --status reads the ci-only unit as armed and scheduled (rc=$RC)"
# FLAG ORDER MUST NOT DECIDE THE MODE: --disarm --ci-only and --ci-only --disarm render the same.
reset_overrides; IOMIT_REPO=1; RUN --disarm --ci-only
assert_eq "$RC" 0 "T5 --disarm --ci-only exits 0"
assert_contains "$(cat "$SVC" 2>/dev/null)" "ExecStart=/bin/bash $FX/scripts/lane-container-reap.sh --ci-only --dry-run" \
    "T5 the disarm keeps --ci-only and flips only the mode flag (order-independent)"
RUN --ci-only --install
assert_contains "$(cat "$SVC" 2>/dev/null)" "--ci-only --apply" "T5 …and re-installing restores the arming"

# the Darwin artifact: a plist is an ARGUMENT VECTOR, so --ci-only must be one <string> element
reset_overrides; IOMIT_REPO=1; EXTRA_ENV=("${DARWIN_ENV[@]}"); RUN --ci-only --install
assert_eq "$RC" 0 "T5 a Darwin --ci-only --install exits 0 with no repo (rc=$RC)"
assert_file "$PLIST" "T5 …and the LaunchAgent plist was installed"
CI_ARGV="$(plist_get "$PLIST" ProgramArguments top)"
assert_contains "$CI_ARGV" "-- --apply --ci-only" "T5 the plist hands the pass both flags (mode first, then --ci-only)"
assert_absent "$CI_ARGV" "--repo" "T5 …and no --repo element is left behind"
assert_eq "$(plist_get "$PLIST" LANE_CONTAINER_REPO env)" "" "T5 …and no LANE_CONTAINER_REPO environment variable"
assert_eq "$(plist_get "$PLIST" LANE_CONTAINER_REPO_SLUG_LIB env)" "" "T5 …and no resolver pin either"
assert_eq "$(plist_get "$PLIST" BOUNDED_LIB env)" "$FX/scripts/lib/bounded.sh" "T5 …while the bounded helper stays pinned"
assert_contains "$OUT" "scope:  ci-only (no repo)" "T5 the Darwin summary says which scope was installed"
RUN --status
assert_eq "$RC" 0 "T5 --status reads the ci-only plist as armed (unit_is_armed sees the --apply element)"
RUN --uninstall >/dev/null 2>&1 || true

echo
echo "install-lane-container-reap-timer.test.sh — passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
