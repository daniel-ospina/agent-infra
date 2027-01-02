#!/usr/bin/env bash
# cloud-cell-bringup.test.sh — the regression contract for agent-infra#1718.
#
# The operator PUSHES the gh token onto the cell as a FILE, so until it is deleted that file is a
# PUSH-CAPABLE credential sitting on a machine we hand between operators. The pre-fix cleanup was
# placed after the guard it was paired with:
#
#     gh auth login --with-token < "$tokfile" || die "gh auth failed from $tokfile"   # ← exits here
#     rm -f "$tokfile" && ok "token file removed"                                     # ← success only
#
# so `die` exited before the delete and the token SURVIVED every failure, every abort, and every
# signal — silently, because a token still on disk changes nothing the operator can see. The same
# `rm -f … && ok …` also swallowed a FAILED removal: nothing was printed and bring-up still reached
# its `CELL READY` banner with the token there.
#
# This suite drives the SHIPPED script end-to-end (not a re-implementation of the cleanup: a check
# that reimplements the logic passes on the broken copy too) and asserts:
#
#   * a FAILING `gh auth login` still removes the token, and does not reach the readiness banner;
#   * an abort BEFORE check_gh is reached (github unreachable) removes it too — the window the
#     pre-fix code left open, since its removal lived inside check_gh and there was no trap;
#   * the non-`die` exit (unknown mode) removes it;
#   * a SIGTERM removes it — and the load-bearing assertion is that the trap's cleanup RAN: an
#     UNTRAPPED fatal signal reaches the parent as 128+signal too and (measured on bash 3.2.57) runs
#     a bare EXIT trap as well, so the rc alone proves nothing either way;
#   * a removal that FAILS is loud and refuses to report readiness (fail-closed, not fail-open);
#   * a keys.env that runs `trap - EXIT` cannot disarm the cleanup (the handlers are re-asserted after
#     the file is sourced — measured: the token survived when they were not);
#   * a token whose parent directory denies traversal is still reported LOUDLY and never produces a
#     readiness banner — `[ -e ]`/`[ -f ]` are false there, so a stat-gated removal would skip it
#     silently, which is the pre-fix failure mode wearing a different hat;
#   * a DEAD STDOUT during the cleanup (the removal LOG write raises SIGPIPE) does not truncate the
#     loop: with two registered secrets BOTH are removed, not just the entry being logged;
#   * NON-VACUITY: a clean run still exits 0 and still prints CELL READY, and a token that is
#     present is genuinely deleted (a suite that never had the file would pass for the wrong reason).
#
# #2100 (the capture extension), added here because the two mechanisms meet in `--check`:
#   * the PROVIDER PROBE reads the provider, not the extension layer — a noisy layer (the measured
#     banner-only shape: `[tortoise-capture] …`, no answer) must NOT turn a healthy provider into
#     `FATAL: provider probe failed`. The stub `pi` reproduces that shape, and the probe's OWN
#     two-check contract is what is pinned: the ISOLATED probe (`--no-extensions`) owns the provider
#     verdict and runs first, then a LAYER-loaded lane-shaped turn (twice) proves the layer can
#     answer. So the noisy case must (i) report no provider failure, (ii) NAME the layer and say the
#     provider is healthy, (iii) not claim CELL READY, and (iv) a broken key must still be blamed on
#     the provider. Dropping or reordering either check turns one of those red (the cases prove the
#     fixture emits no LANE_READY with the layer loaded and DOES answer in isolation, so none can
#     pass vacuously);
#   * the ANSWER IS READ FROM THE WHOLE STREAM — the measured defect was `pi -p … 2>&1 | tail -3`,
#     so a regression that re-narrows either probe to its last lines must go red. The `trailing`
#     fixture answers FIRST and then prints three banner lines (the noisy layer writing AFTER the
#     answer), so its answer is outside any 3-line tail: re-applying `| tail -3` to the isolated
#     probe reads as a provider failure and re-applying it to the layer probe blames a HEALTHY layer
#     for swallowing the turn (both verified red against the mutated script).
#   * the DENY IS CELL-BOUND, not ship-list-bound — `pi-bootstrap/tests/test-cell-install.sh` run 2b
#     removes both denied rows from a COPY of manifest.json and proves the install half still
#     removes, and the verify half still refuses, a copy left on the cell;
#   * a cell that CARRIES `tortoise-capture` fails the installer's read-back at the named (b) call
#     (`capture extension present on a cell: …`) and `--check` SURFACES that line — it used to
#     discard the verify output entirely, so the reason the box kept re-breaking itself appeared
#     nowhere in the log. The run then repairs the cell (that IS the fix: the deny removes it), and
#     the evidence asserted here is the named line plus the extension's absence — never a claim of
#     readiness over a failed read-back;
#   * with the extension ABSENT and the provider healthy, `--check` reports NO provider failure.
#
# #2024 (the provider CREDENTIAL STORE), added here because the store is what the probe CANNOT see:
#   `~/.pi/agent/auth.json` was `{}` on all five cells, pi exits with `No API key found` in ~8 s, and
#   the probe still answers (it runs with the env the bring-up just sourced) while every LANE dies
#   (lanes source nothing). The arms pin all four behaviours of the repair: materialise from the
#   box's own `keys.env` (mode 600, pi's shape), REPORT it as a repair, REFUSE when `keys.env`
#   carries no provider key (no guessing, no ambient source), and MERGE into an existing store
#   without dropping an entry it did not write — plus the second home, which a lane and an operator
#   read differently.
#
# Hermetic: temp HOME/state/token path, stubbed toolchain, no network, and GH_TOKEN_FILE keeps it
# away from the REAL /tmp/.gh-tok. Run:  bash scripts/cloud-cell-bringup.test.sh
# ⚠️ `--check` now also provisions the operational layer (#1723) from the checkout this script
# lives in, so the clean-run case installs it into the temp CELL_HOME: that is why the stub set
# carries an offline `npm` and leaves `python3` to the host (see the stub block below).
# ⚠️ That hermeticity is a property of the FIXED script: GH_TOKEN_FILE is introduced by this fix, so
# running this suite against the PRE-FIX script (to show it is red) reads and `rm -f`s the real
# /tmp/.gh-tok of whatever host runs it. Do that only where that file does not exist (as here).

set -uo pipefail

# #2235: the suite must not inherit an ambient repo selector. gh gives `GH_REPO` precedence over the
# checkout for every call that omits `--repo`, so a value exported by the developer's shell (or by a
# cell's keys.env) would be judged against every fixture checkout's origin — reddening unrelated arms
# and letting this harness carry the very defect the new conformance arm exists to catch.
unset GH_REPO

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRINGUP="$HERE/cloud-cell-bringup.sh"

PASS=0; FAIL=0; SKIP=0
ok()  { PASS=$((PASS + 1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }
skip() { SKIP=$((SKIP + 1)); echo "  ⏭ SKIPPED — $1"; }
say_case() { echo; echo "── $1 ──"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/cloud-cell-1718.XXXXXX")"
# The scheduled layer (agent-infra#1864) runs the declarations it is pointed at, so it is pointed at
# a HERMETIC fixture here: without TEMPLATES_DIR the shipped templates would run the REAL reapers
# (pi-reap-idle.sh is armed with REAP_DRY_RUN=0) against this host, which is not a test. The loop is
# stopped on the way out — a detached loop outlives the suite otherwise and keeps ticking at a
# deleted directory.
export TEMPLATES_DIR="$T/schedule-templates"
# ⛔ ONE LOOP PER BOX (#2890), pinned into the fixture: without this the scheduled layer this suite
# brings up would contend with the HOST's own production scheduler (the cell lock is deliberately not
# scoped to the state dir), so the suite would either fail or silently exercise nothing.
export FLEET_SCHEDULE_LOCK_ROOT="$T/box-lock"
# #4414: keep unrelated hermetic fixtures offline/deterministic; dedicated Track 4 case below exercises live cell-dns-diag.sh.
export DOCTOR_DNS_DIAG=off
mkdir -p "$TEMPLATES_DIR"
printf '# fixture: nothing retired\n' > "$TEMPLATES_DIR/RETIRED"
cat > "$TEMPLATES_DIR/com.test.bringup-schedule.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>Label</key><string>com.test.bringup-schedule</string>
    <key>ProgramArguments</key>
    <array><string>/bin/sh</string><string>-c</string><string>echo ran >> "$T/schedule-marker"</string></array>
    <key>StartInterval</key><integer>3600</integer>
</dict>
</plist>
PLIST
# `chmod -R u+w` first: one case makes a parent directory unwritable to force `rm -f` to fail, and
# the suite must still be able to clean up after itself.
# ⛔ THE STUB'S LIVENESS DOUBLE IS REAPED HERE, AND ONLY WHILE ITS COMMAND IS STILL `sleep` (#3900). The suite
# starts ONE long-lived `sleep` as the unit's MainPID, because the install verdict requires a live MainPID
# (`install-controller-service.sh:1823`). A pid can be RECYCLED between the run and this trap, and killing
# whatever now owns it would be worse than leaking one sleeper — so the command is re-checked before the kill,
# exactly as install-controller-service.test.sh's own cleanup does.
trap 'HOME="$T/home" CELL_HOME="$T/home" TEMPLATES_DIR="$T/schedule-templates" python3 "$HERE/fleet-schedule.py" --stop >/dev/null 2>&1; case "${STUB_UNIT_PID:-}" in ""|*[!0-9]*) ;; *) [ "$(ps -o comm= -p "$STUB_UNIT_PID" 2>/dev/null)" = sleep ] && kill -9 "$STUB_UNIT_PID" 2>/dev/null ;; esac; chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT

if [ -f "$BRINGUP" ]; then ok "shipped script present: cloud-cell-bringup.sh"
else bad "missing $BRINGUP"; echo; echo "  PASS=$PASS FAIL=$FAIL"; exit 1; fi

# ── stubbed toolchain (no network, no real gh, no real pi) ───────────────────────────────────────
STUB="$T/stub"; mkdir -p "$STUB"
for c in uv tmux docker; do
  printf '#!/bin/sh\nexit 0\n' > "$STUB/$c"; chmod +x "$STUB/$c"
done
# `python3` is deliberately NOT stubbed. The operational layer's installer parses the farm set out
# of setup.sh, reads the ship-list out of manifest.json and merges settings.json with the REAL
# python3 — a no-op stub makes it parse nothing and refuse loudly by its own floor (which is the
# right answer on a cell without python3, so this suite runs against the host's interpreter).
# `npm` is stubbed because the layer installs each extension's declared dependencies: no network,
# and a POPULATED `node_modules` is what the installer reads back as "dependencies present" (a real
# `npm install` writes the lockfile it resolved, and an empty directory is refused by --verify).
printf '#!/bin/sh\nmkdir -p node_modules\necho x > node_modules/.package-lock.json\nexit 0\n' > "$STUB/npm"
# `git --version` is parsed for a version; `git -C <repo> rev-parse --short HEAD` is echoed into the
# "repo present" line. `git -C <repo> config …` output is ignored.
# ⛔ `GIT_STUB_REAL=1` DELEGATES THE WORKTREE VERBS TO THE REAL GIT. The harness-PIN cases (§below)
# must exercise a REAL linked worktree — `git worktree add` and the `worktree list --porcelain` read are
# the subject — and a stub that answers `abc1234` to every command cannot prove either. Only those verbs
# delegate: everything else keeps the fake answers the rest of this suite is written against, so no
# other case changes behaviour. Delegating by VERB (not by case) is deliberate: a fixture that switched
# git off wholesale would make check_repo/check_gh answer differently and redden unrelated arms.
printf '#!/bin/sh\ncase "$1" in --version) echo "git version 2.39.0";; *)\n  if [ -n "${GIT_STUB_REAL:-}" ]; then\n    case "$2" in "$CELL_HOME/harness"/*) exec /usr/bin/git "$@" ;; esac\n    case "$*" in *" rev-parse --git-dir"*|*" rev-parse --git-common-dir"*|*" worktree list"*|*" worktree add"*|*" worktree remove"*|*" rev-parse --verify"*|*" config --local --get remote.origin.url"*) exec /usr/bin/git "$@" ;; esac\n  fi\n  echo abc1234;; esac\n' > "$STUB/git"
# The probe stub also has to be able to reproduce the MEASURED #2100 shape: a layer that emits banner
# lines and NEVER reaches the model, so the output carries no answer at all. It only answers when the
# probe asks for a provider with extensions DISABLED (`--no-extensions`). That is what makes the
# two-check contract testable: the provider verdict comes from the ISOLATED probe, and the LAYER turn
# goes red on this fixture — so the run must FAIL naming the layer, and must NOT report a provider
# failure. `broken` models the other attribution: the provider itself rejects the key in EVERY mode,
# so the run dies on the 401 arm. `instruction` prints the INSTRUCTION ITSELF (the vacuous-pass shape
# an extractor that accepted any matching line would take for an answer). `verbose` answers with the
# instruction embedded in a sentence — a REAL answer, which the extractor must accept (`-xF` narrows
# the refusal to a byte-identical line; a `-vF` version wrongly drops this one). `trailing` answers
# FIRST and then prints three banner lines, which is the shape that `| tail -3` mis-read as the
# answer. `PI_STUB_LOG`, when
# set, records one line per model call, so a case can prove how many calls actually ran.
cat > "$STUB/pi" <<'STUB'
#!/bin/sh
[ "$1" = "--version" ] && { echo "0.85.1"; exit 0; }
[ -n "${PI_STUB_LOG:-}" ] && echo call >> "$PI_STUB_LOG"
if [ "${CELL_RESEARCH_LAUNCH:-}" = 1 ]; then
  inherited=false
  [ -z "${PERPLEXITY_API_KEY:-}" ] || inherited=true
  printf '[cell-research] inherited=%s web_search=true\n' "$inherited" >&2
fi
has_ne=0
for a in "$@"; do [ "$a" = "--no-extensions" ] && has_ne=1; done
if [ "${PI_STUB_MODE:-normal}" = broken ]; then
  printf '{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}\n'
  exit 0
fi
if [ "${PI_STUB_MODE:-normal}" = instruction ]; then
  printf 'Reply with exactly: LANE_READY\n'
  exit 0
fi
if [ "${PI_STUB_MODE:-normal}" = verbose ]; then
  printf 'Sure — the model replied: Reply with exactly: LANE_READY\n'
  exit 0
fi
if [ "${PI_STUB_MODE:-normal}" = trailing ]; then
  # The MEASURED shape of the original defect, mirrored: the answer is IN the stream and the last
  # three lines are a noisy layer's banner written AFTER it. `pi -p … | tail -3` read those three
  # lines as the answer, so the answer that had arrived was discarded. Emitted in BOTH modes
  # (isolated and layer-loaded) on purpose: whichever probe re-acquires a `| tail -3` loses its
  # answer here, so neither half can regress unnoticed.
  printf 'LANE_READY\n'
  printf '[tortoise-capture] install probe recorded (harness=pi)\n'
  printf '[tortoise-capture] spool flush (session_start): filed 0, deferred 2, skipped 320 (320 waiting on backoff)\n'
  printf '[tortoise-capture] spool close: 0 filed this turn\n'
  exit 0
fi
if [ "${PI_STUB_MODE:-normal}" = slowlayer ] && [ "$has_ne" -eq 0 ]; then
  # What `timeout` leaves behind when it kills the child: no output, exit 124.
  exit 124
fi
if [ "${PI_STUB_MODE:-normal}" = mixedlayer ] && [ "$has_ne" -eq 0 ]; then
  # A MIX: attempt 1 completes with banner-only output, attempt 2 is killed at 120 s. The run must
  # NOT claim "timed out on both attempts" (it would discard attempt 1's banner evidence) and must
  # NOT accuse an extension of a completed call.
  _c=0
  [ -f "${PI_STUB_COUNT:-/dev/null}" ] && _c="$(cat "${PI_STUB_COUNT:-/dev/null}" 2>/dev/null || echo 0)"
  _c=$((_c + 1)); [ -f "${PI_STUB_COUNT:-/dev/null}" ] && printf '%s\n' "$_c" > "${PI_STUB_COUNT:-/dev/null}"
  if [ "$_c" -eq 1 ]; then
    printf '[tortoise-capture] install probe recorded (harness=pi)\n'
    exit 0
  fi
  exit 124
fi
if [ "${PI_STUB_MODE:-normal}" = noisy ] && [ "$has_ne" -eq 0 ]; then
  printf '[tortoise-capture] install probe recorded (harness=pi)\n'
  printf '[tortoise-capture] spool flush (session_start): filed 0, deferred 2, skipped 320 (320 waiting on backoff)\n'
  exit 0
fi
echo LANE_READY
STUB
# check_provider wraps the probe in `timeout 120 pi …`; GNU timeout is not on every dev box (macOS
# has none), so it is stubbed here rather than assumed.
printf '#!/bin/sh\nshift\nexec "$@"\n' > "$STUB/timeout"
# rm shim — delegates to the real rm, but PARKS first when RM_STUB_SLOW is set, so a case can deliver
# a second signal while the EXIT trap's cleanup is genuinely in flight. Leave RM_STUB_SLOW unset and
# it is transparent.
printf '#!/bin/sh\ncase "$*" in\n  *.gh-tok*) if [ -n "${RM_STUB_SLOW:-}" ]; then [ -n "${RM_STUB_MARK:-}" ] && : > "$RM_STUB_MARK"; sleep 2; fi ;;\nesac\nexec /bin/rm "$@"\n' > "$STUB/rm"
# check_network reads the http_code from stdout. `slow` parks the script there so a SIGTERM can be
# delivered while it is genuinely in flight (and writes a marker so the test does not race startup).
printf '#!/bin/sh\ncase "${CURL_STUB_MODE:-normal}" in\n  fail) echo 000 ;;\n  slow) : > "$CURL_STUB_MARK"; sleep 2; echo 200 ;;\n  *) echo 200 ;;\n  esac\n' > "$STUB/curl"
# A gh that can be told to reject the token. Failing `auth login` is the shape the issue measured.
printf '#!/bin/sh\nmode="${GH_STUB_MODE:-ok}"\ncase "$1 $2" in\n  "auth login")   [ "$mode" = fail ] && exit 1; exit 0 ;;\n  "auth status")  exit 0 ;;\n  "api user")     echo tester; exit 0 ;;\n  "api repos"*)   echo true; exit 0 ;;\nesac\nexit 0\n' > "$STUB/gh"
# ── the disk-reaper timer installer (#2032) ──────────────────────────────────────────────────────
# The bring-up now INSTALLS an hourly systemd timer. This suite must never touch the real
# /etc/systemd/system, so the unit dir is redirected to a fixture dir and `systemctl` is the shim
# below: an installer that reaches the real systemd during a test is a test that can change the host.
# SYSTEMCTL_STUB_MODE=fail makes `daemon-reload`/`enable` refuse, which is the shape of a cell whose
# scheduler cannot be armed — the bring-up must refuse that cell rather than certify it.
export SYSTEMD_UNIT_DIR="$T/systemd-units"
# ⛔ THE READ SIDE TOO, OR THE SUITE CHANGES THE HOST (review P2, #2402). `SYSTEMD_UNIT_DIR` is the
# installer's WRITE seam; `installed_units`/`find_installed_unit` READ `${CONTROLLER_SYSTEM_UNIT_DIR:-
# /etc/systemd/system}` and `$HOME/.config/systemd/user`, and `--install` refuses when a second copy is
# already installed. Pinning only the write side left every read-back arm reading this box — so on any cell
# that has run install-controller-service.sh (the exact box shape this PR creates) the new controller check
# sees a foreign copy, `--install` refuses, and the bring-up dies on its own deployment target. The
# installer's own suite pins both seams for the same reason; HOME is pinned with them because the user-scope
# directory is derived from it.
export CONTROLLER_SYSTEM_UNIT_DIR="$T/systemd-units"
export HOME="$T/home"
# ⛔ THE FIXTURE FARMS THE SUPERVISOR, AND THAT IS NOT COSMETIC (agent-infra#2697). `check_controller_service`
# hands the installer the LAYER's supervisor as a PREFERENCE, and the installer SKIPS it when it cannot survive
# a cleaning — which is the case whenever this suite runs from a lane worktree (`.worktrees/`), the exact
# shape #2697 measured. What it falls through to is this farm, so a fixture home with an empty
# `.pi/agent/scripts` would leave the controller install with nowhere durable to land. A cell whose farm has
# no supervisor (an install predating `fleet_srcs`'s entry, or a removed copy — #1938, whose delivery residual
# this PR closes) is the shape that then gets the installer's loud refusal — correct
# on a worktree, and not what these arms are about.
mkdir -p "$T/home/.pi/agent/scripts"
cp "$HERE/cloud-cell-supervisor.sh" "$T/home/.pi/agent/scripts/cloud-cell-supervisor.sh"
# The one-home check (#2916) refuses a cell-state path under a volatile root that is NOT under
# CELL_HOME. This fixture's home IS under the host's temp dir, so the shipped default (`/tmp:/var/tmp`)
# would redden every arm on a Linux host for the fixture's own sake. Same kind of seam as
# SYSTEMD_UNIT_DIR above; the shipped default is what cloud-cell-bringup.verify.test.sh's red arms use.
export CELL_VOLATILE_ROOTS=/nonexistent-fixture-volatile-root
# The account home is a passwd-record lookup — which a suite cannot pin, and which would resolve to
# the RUNNER's own home: the store repair would then write a fixture credential into the developer's
# ~/.pi/agent and the deny sweep would look at their extensions. Pinned EMPTY here (the second-home
# leg is then inert); each arm that exercises it sets it explicitly. Same kind of seam as
# SYSTEMD_UNIT_DIR / SWAP_SUDO / CELL_VOLATILE_ROOTS above.
export CELL_ACCOUNT_HOME=""
export SYSTEMCTL="$STUB/systemctl"
# ⛔ THE STUB'S MainPID IS A *LIVE* PROCESS, NOT A LITERAL (agent-infra#3900 / #2627). The install verdict now
# requires the unit's MainPID to be ALIVE after the proof wait (`kill -0`, `install-controller-service.sh:1823`),
# because a heartbeat whose author is gone is the false pass that gate exists to catch. A shim answering the
# literal `1234` models a DEAD controller on any host where 1234 is free — measured 2026-11-11: this shard went
# red on CI with `eldato-orchestrator.service is 'active' but its MainPID 1234 is NOT live`, 23 assertions, all
# downstream of it — while a host that HAPPENS to have a live pid 1234 would pass the same arm for the wrong
# reason (a fixture that grades the host's process table either way). So this suite starts ONE long-lived
# `sleep` of its own and the shim ANSWERS that pid — the shape install-controller-service.test.sh's double
# already uses (`:217-230`): a process alive ACROSS REPEATED installs, so the idempotency arms ("install twice
# changes nothing") are not turned into a false RED by a pid tied to one invocation.
# ⛔ THE SUITE OWNS THE PROCESS, THE SHIM ONLY REPORTS IT — and that is deliberate. First cut had the SHIM start
# the sleeper and record it in a file, which leaked one orphan per run: MEASURED, an invocation whose state
# variable did not reach the shim printed `cannot create : Directory nonexistent`, STARTED a `sleep 900` anyway
# (`&` precedes the redirect failure) and left it with no record, so the trap reaped a file that was never
# written. A process the SUITE starts is held in a shell variable, reaped by this shell's own EXIT trap, and
# cannot be orphaned by any child's environment; if the value ever fails to reach the shim, the shim answers
# `MainPID=` and the install refuses LOUDLY (the MainPID-0 arm) instead of leaking silently.
sleep 900 >/dev/null 2>&1 &
STUB_UNIT_PID=$!
export SYSTEMCTL_MAINPID="$STUB_UNIT_PID"
printf '#!/bin/sh\ncase "$*" in\n  *is-enabled*) echo enabled ;;\n  *is-active*) echo active ;;\n  *list-timers*) echo "Mon 2026-10-19 00:30:00 UTC 1h left Sun 2026-10-18 23:30:00 UTC 3h ago eldato-disk-reaper.timer eldato-disk-reaper.service" ;;\n  *MainPID*) echo "MainPID=${SYSTEMCTL_MAINPID:-}" ;;\n  *NRestarts*) echo "NRestarts=0" ;;\n  *show*) echo 0 ;;\n  *start*) mkdir -p "$CELL_HOME/orchestrator" 2>/dev/null; date +%%s > "$CELL_HOME/orchestrator/heartbeat" 2>/dev/null; exit 0 ;;\n  *enable*|*daemon-reload*) [ "${SYSTEMCTL_STUB_MODE:-ok}" = fail ] && exit 1; exit 0 ;;\n  *) exit 0 ;;\nesac\n' > "$STUB/systemctl"
chmod +x "$STUB"/*   # glob, not an explicit "$STUB/git" "$STUB/pi" … list: the main-worktree-guard's script
                     # walker reads the literal token "$STUB/git" + a following $VAR as a NON-STATIC `git`
                     # invocation and fails closed, blocking the suite from running at all.

# ── swap provisioning (agent-infra#2390) ─────────────────────────────────────────────────────────
# The bring-up now CREATES SWAP, which needs root. This suite must never create swap on (or edit
# /etc of) the host that runs it, so every path the step touches is redirected into $T and the
# kernel-side commands are shims whose effects land in a FIXTURE that stands in for /proc/swaps.
# The seam is the same one the script documents (`SWAP_SUDO`), emptied here so nothing escalates.
# ⛔ The fixture is not proof of the kernel — the real read-back is `swapon --show` on a cell. What
# these cases pin is the SHIPPED logic: what it creates, what it skips on a re-run, and what it says
# when it cannot act.
export SWAPFILE="$T/swapfile"
export SWAP_MB="4096"          # pinned so the cases do not depend on the RAM of the host running them
export SWAP_PROC="$T/proc-swaps"
export SWAP_FSTAB="$T/fstab"
export SWAP_SYSCTL_CONF="$T/sysctl.d/99-cell-swap.conf"
export SWAP_SYSCTL_FILE="$T/swappiness"
export SWAP_SUDO=""           # no escalation in a test; a case overrides it with `false`
export SWAP_AVAIL_KB=104857600  # 100 GiB free: the refusal is exercised deliberately only
mkdir -p "$T/sysctl.d"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"   # header only: no swap, the measured shape
: > "$T/fstab"
printf '60\n' > "$T/swappiness"                                     # the image default, so the pin is a CHANGE
SWAP_LOG="$T/swap-calls.log"
# `fallocate` allocates SPARSELY for the fixture (dd seek), so a 4 GiB request costs no disk here.
printf '#!/bin/sh\nsz=""; prev=""; f=""\nfor a in "$@"; do [ "$prev" = "-l" ] && sz="$a"; f="$a"; prev="$a"; done\nn="${sz%%M}"\ndd if=/dev/zero of="$f" bs=1048576 count=0 seek="$n" 2>/dev/null || exit 1\n[ "$(wc -c < "$f")" = "$((n * 1048576))" ] || exit 1\n[ -n "${SWAP_STUB_LOG:-}" ] && echo "fallocate $sz $f" >> "$SWAP_STUB_LOG"\nexit 0\n' > "$STUB/fallocate"
printf '#!/bin/sh\n[ -n "${SWAP_STUB_LOG:-}" ] && echo "mkswap $*" >> "$SWAP_STUB_LOG"\nexit 0\n' > "$STUB/mkswap"
# `swapon <file>` appends a REAL /proc/swaps row (path, type, size_kb, used_kb, prio) to the fixture,
# so the script's own reading of the swap record is what the case asserts on. `--show` is only there
# for a hand-run on the fixture; the script itself deliberately reads the record instead.
printf '#!/bin/sh\n[ "$1" = "--show" ] && { cat "$SWAP_PROC"; exit 0; }\n[ -n "${SWAP_STUB_LOG:-}" ] && echo "swapon $*" >> "$SWAP_STUB_LOG"\nkb=$(( $(wc -c < "$1") / 1024 ))\ngrep -qF "$1" "$SWAP_PROC" 2>/dev/null || printf "%%s file %%s 0 -2\\n" "$1" "$kb" >> "$SWAP_PROC"\nexit 0\n' > "$STUB/swapon"
printf '#!/bin/sh\n[ -n "${SWAP_STUB_LOG:-}" ] && echo "swapoff $*" >> "$SWAP_STUB_LOG"\ngrep -vF "$1" "$SWAP_PROC" > "$SWAP_PROC.tmp" 2>/dev/null && mv "$SWAP_PROC.tmp" "$SWAP_PROC"\nexit 0\n' > "$STUB/swapoff"
printf '#!/bin/sh\n[ -n "${SWAP_STUB_LOG:-}" ] && echo "sysctl $*" >> "$SWAP_STUB_LOG"\nfor a in "$@"; do case "$a" in vm.swappiness=*) printf "%%s\\n" "${a#vm.swappiness=}" > "$SWAP_SYSCTL_FILE" ;; esac; done\nexit 0\n' > "$STUB/sysctl"
chmod +x "$STUB"/*
# ── fixtures: a HOME, a pre-existing clone (so check_repo never reaches the network), a keys.env ──
mkdir -p "$T/home" "$T/tok" "$T/ident-empty"
# ⛔ EXPORTED, NOT ONLY PASSED BY `br()`. `br()` sets it for the arms it runs, but eight invocations in
# this file call the bring-up DIRECTLY (the token-lifetime and standalone arms) — and with the SHIPPED
# default they would walk `/tmp/cell-ai` and `/tmp/cell-home` on the host that runs the suite. On a real
# cell `/tmp/cell-ai` IS an agent-infra checkout, so those arms would scan the machine and die at
# `check_repo_identity` BEFORE reaching their own subject: a host dependency wearing a test's clothes,
# the exact defect the `br()` comment below documents for the repo selectors. An explicit per-case
# `REPO_IDENTITY_ROOTS` (or `BR_IDENT_ROOTS`) still wins over this default.
export REPO_IDENTITY_ROOTS="$T/ident-empty"

# ── repo identity (agent-infra#3521): the fixture boxes ──────────────────────────────────────
# The walk is hermetic by seam: every `br` run points `REPO_IDENTITY_ROOTS` at `$T/ident-empty`
# unless the case names a fixture population, so the SHIPPED default (the cell's one home,
# `/tmp/cell-ai`, `/tmp/cell-home`) never grades the machine that runs this suite. The checkouts are
# REAL git repositories with a REAL `remote.origin.url`, because the subject IS what `git config`
# reports — a `.git` directory with a hand-written config file would test the reader's tolerance
# instead of its answer.
mk_checkout() { # <dir> <origin-url> <tag>
  mkdir -p "$1" || return 1
  git init -q "$1" >/dev/null 2>&1 || return 1
  git -C "$1" config user.email fixture@example.invalid >/dev/null 2>&1
  git -C "$1" config user.name fixture >/dev/null 2>&1
  git -C "$1" config commit.gpgsign false >/dev/null 2>&1
  git -C "$1" remote add origin "$2" >/dev/null 2>&1 || return 1
  printf '%s\n' "$3" > "$1/fixture" || return 1
  git -C "$1" add -A >/dev/null 2>&1 || return 1
  git -C "$1" commit -q -m "$3" >/dev/null 2>&1 || return 1
}
# ⛔ A REAL CHECKOUT, NOT AN EMPTY `.git` DIRECTORY (measured on CI, 2026-10-24). `mkdir -p "$T/cell/.git"`
# is not a repository: real git refuses it, so the disk-reaper installer's `git -C <path> rev-parse
# --git-dir` dropped the ONLY candidate it could have scanned and refused to install. Locally that was
# masked because the developer shell exports AGENT_INFRA_PATH, which the installer accepted instead —
# the arm then asserted a unit whose DISK_REAPER_REPOS named the DEVELOPER'S checkout, not the cell's.
git init -q "$T/cell" >/dev/null 2>&1 || { echo "fixture: git init failed" >&2; exit 1; }
git -C "$T/cell" -c user.email=fixture@example.invalid -c user.name=fixture -c commit.gpgsign=false \
    commit -q --allow-empty -m fixture >/dev/null 2>&1 || { echo "fixture: git commit failed" >&2; exit 1; }
# ⛔ THE DECISION-GATE KEY IS PART OF A HEALTHY CELL'S keys.env (agent-infra#2642): the bring-up now
# REFUSES a box whose owner-question gate cannot fire, so a fixture that omits it cannot reach
# CELL READY — and (because this home is reused) every later arm would redden behind it. The store it
# materialises from this line is what the later arms (which rewrite $T/keys.env) inherit.
printf 'DEEPSEEK_API_KEY=fake\nTYPESAFE_API_KEY=fake-jev-key\n' > "$T/keys.env"
TOK="$T/tok/.gh-tok"
printf 'ghp_FAKE_PUSH_CAPABLE_TOKEN\n' > "$TOK"   # (re-created per case; asserted deleted after)
TOK_BODY="$(cat "$TOK")"

# check_dispatch (agent-infra#1736) runs the REAL `refresh-candidates.sh --check` whenever the
# harness is resolvable, which it is from a full checkout — and this suite's fixture clone has no
# tools/collision_preflight.py, so the real check dies before the banner and every case that expects
# a clean run goes red. HARNESS is the documented override: pinning it at a non-existent directory
# takes check_dispatch's `warn … return 0` path, keeping this suite about #1718's secret lifetime
# and not about whether the fixture repo can be provisioned for dispatch. Exported so it reaches
# `br()` and every inline invocation below (they add vars as a command prefix, which does not clear
# the already-exported environment).
export HARNESS="$T/no-harness"

# ── a REAL harness checkout to pin FROM (the measured trap this suite pins) ────────────────────────
# `check_harness_pin` materialises a LINKED WORKTREE (`git worktree add --detach`) and refuses a pin
# root that is a directory of sha-named COPIES. Both are git facts a stub cannot answer, so the fixture
# is a throwaway bare-origin repo with a real `origin/main` and a real harness tree, and the git stub
# delegates the worktree verbs for every case (GIT_STUB_REAL). It is also the honest shape of a new
# box: bring-up pins from the checkout it trusts, not from a hand-copy.
INFRA="$T/infra"; INFRA_ORIGIN="$T/infra-origin.git"
mkdir -p "$INFRA/scripts/orchestrator-harness"
git init -q --bare "$INFRA_ORIGIN"
git init -q "$INFRA"
git -C "$INFRA" config user.email test@test.local
git -C "$INFRA" config user.name test
git -C "$INFRA" config commit.gpgsign false
printf '#!/bin/bash\n: controller\n' > "$INFRA/scripts/orchestrator-harness/orch-loop.sh"
chmod +x "$INFRA/scripts/orchestrator-harness/orch-loop.sh"
cp "$HERE/cloud-cell-supervisor.sh" "$INFRA/scripts/cloud-cell-supervisor.sh"
git -C "$INFRA" add -A
git -C "$INFRA" commit -q -m "fixture harness"
git -C "$INFRA" branch -M main
git -C "$INFRA" remote add origin "$INFRA_ORIGIN"
git -C "$INFRA" push -q origin main
export HARNESS_REPO="$INFRA" GIT_STUB_REAL=1

# repin_from_layer_checkout — give the cell home the pin record a PROVISIONED cell really carries.
#
# ⛔ WHY THIS EXISTS (#4373). `cell-install.sh --install` now runs the dirty-checkout pre-flight FIRST,
# and it grades the cell's `state/HARNESS-PIN` against THE CHECKOUT IT INSTALLS FROM: an unresolvable
# pin is rc=2, which the installer turns into `INSTALL INCOMPLETE` (an unreachable pin is not a clean
# checkout — that is the false-PASS class #4373 exists to close).
#
# This suite's pin is materialised from `$INFRA`, a throwaway repo that stands in for the harness
# checkout, while the operational layer is installed from the runner's own agent-infra checkout — so
# the record `check_harness_pin` leaves names a commit NO real checkout can resolve. That pairing
# cannot occur on a cell: bring-up resolves the pin from `HARNESS_REPO`, defaulting to the very
# `LAYER_ROOT` it installs the layer from (cloud-cell-bringup.sh, `check_harness_pin`), so a cell's pin
# is a commit of the checkout that grades it. Where the two DO diverge (another clone of agent-infra,
# ahead of the layer checkout) the refusal is correct and actionable — the layer would farm
# behind-pin bytes, which is #4373 itself.
#
# So an arm that hands the REAL installer an already-provisioned cell home uses THIS instead of
# inheriting the fixture repo's sha.
repin_from_layer_checkout() {
  mkdir -p "$T/home/.pi/agent/state"
  printf '%s\n%s\n' "$(git -C "$HERE/.." rev-parse HEAD)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$T/home/.pi/agent/state/HARNESS-PIN"
}

# br <gh-mode> <curl-mode> [extra args…] — run the REAL script with the stub toolchain. Capture rc
# in BR_RC and combined output in BR_OUT, exactly as cloud-cell-supervisor.test.sh does.
BR_RC=0; BR_OUT=''
br() {
  # ${BR_EXTRA_ENV:+$BR_EXTRA_ENV} is expanded UNQUOTED on purpose (it carries `NAME=value` pairs), so a
  # value with whitespace would make `env` treat the remaining words as the command: the bring-up never
  # runs, `env` exits 127, and an arm asserting only a non-zero rc passes VACUOUSLY. Refuse it here.
  case "${BR_EXTRA_ENV:-}" in
    *[[:space:]]*) echo "fixture: BR_EXTRA_ENV must not contain whitespace (got '$BR_EXTRA_ENV')" >&2; exit 1 ;;
  esac
  # ⛔ HERMETIC FROM THE BOX (measured on a fresh CI runner, 2026-10-24). Every ambient repo variable is
  # CLEARED here, because the disk-reaper installer falls back to them when nothing tells it which repo
  # to scan: with $AGENT_INFRA_PATH exported by a developer's shell the install succeeded locally while
  # the SAME suite failed 24 arms on CI, where nothing is exported — a host dependency wearing a test's
  # clothes. With them cleared, the only repo the installer can learn about is the one the bring-up
  # passes from its own verified checkout, which is what the `Environment=DISK_REAPER_REPOS=` arm asserts.
  # `-u DEEPSEEK_API_KEY` for the SAME reason as the repo vars: on a developer's box the provider key is
  # exported and the run sails past `check_provider`, while on a bare runner the identical invocation
  # dies there - measured 2026-10-24, where the GH_REPO-ordering arm asserted an `ok: gh login` line the
  # CI run never reached (the key it needed came from the author's shell, not from the fixture). An arm
  # that needs a key must pass one explicitly (`BR_EXTRA_ENV=...`), so no arm silently inherits one.
  # BOTH provider keys the bring-up accepts (`cloud-cell-bringup.sh`: it refuses only when NEITHER is
  # set), so an ambient `ANTHROPIC_API_KEY` cannot stand in for the fixture's either — measured: with
  # only that key ambient, the pre-fix ordering arm PASSED locally for the wrong reason.
  # `GH_REPO` too: an operator shell exporting the fleet's slug would let the "a GLOBAL GH_REPO pushed
  # in keys.env is DROPPED" arm stay green even with its own post-source drop deleted (measured: the
  # mutated bring-up still passed that arm as `GH_REPO=daniel-ospina/tortoise` ambient, and reddened
  # without it). The one arm that needs an ambient slug asks for it by name.
  # `INFRA_ROOT` is cleared for the same reason as the others: the bring-up tries it FIRST when it
  # resolves the infra checkout, so a developer shell that exports it makes the layer arms grade a
  # DIFFERENT checkout (measured: an ambient decoy's installer ran and the suite still reported 142/0).
  # `HARNESS_PIN_DIR` / `HARNESS_PIN_FILE` are cleared for the SAME reason, and the measurement is this
  # suite's own: with them ambient — every cell exports both to its children
  # (`cloud-cell-supervisor.sh`, `launchd-controller.sh`) — the bring-up grades THIS BOX's pin instead of
  # the fixture's, `check_harness_pin` FATALs on `/home/cmux/harness exists but is NOT a git worktree of
  # $T/infra`, and the whole suite collapses (measured on a pin-exporting box: PASS=238 FAIL=78 here vs
  # PASS=236 FAIL=77 on the unmodified `origin/main`, i.e. 76 arms red for one ambient seam rather than
  # for anything the PR under test did). That is the identical "host dependency wearing a test's clothes"
  # class the two paragraphs above record, one seam over; the arms that need a pin ask for one by name
  # through `BR_EXTRA_ENV`, which is applied AFTER these clears.
  # `LANE_CONTAINER_CI_ONLY` / `REAP_CI_CLOCK_MARGIN_S` are cleared for the SAME class of reason
  # (agent-infra#4435): they are legitimate ambient settings on a runner host, and the bring-up installs the
  # container schedule, so an arm must grade the fixture and not this box.
  BR_OUT="$(env -u AGENT_INFRA_PATH -u INFRA_ROOT -u TORTOISE_REPO -u DISK_REAPER_REPOS -u LANE_CONTAINER_REPO -u GH_REPO \
            -u LANE_CONTAINER_CI_ONLY -u REAP_CI_CLOCK_MARGIN_S \
            -u DEEPSEEK_API_KEY -u ANTHROPIC_API_KEY \
            -u TYPESAFE_API_KEY -u JEV_API_KEY \
            -u HARNESS_PIN_DIR -u HARNESS_PIN_FILE \
            PATH="$STUB:$PATH" REPO="${BR_AMBIENT_REPO:-}" GH_REPO="${BR_GH_REPO:-}" \
            ${BR_EXTRA_ENV:+$BR_EXTRA_ENV} \
            CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="${BR_ENV_FILE:-$T/keys.env}" \
            GH_TOKEN_FILE="$TOK" GH_STUB_MODE="$1" CURL_STUB_MODE="$2" \
            REPO_SLUG="daniel-ospina/tortoise" \
            REPO_IDENTITY_ROOTS="${BR_IDENT_ROOTS:-$T/ident-empty}" \
            bash "$BRINGUP" "${@:3}" 2>&1)"
  BR_RC=$?
}

# ── 1) the measured defect: a REJECTED token ─────────────────────────────────────────────────────
say_case "gh auth login FAILS (the measured #1718 shape)"
printf '%s\n' "$TOK_BODY" > "$TOK"
br fail normal --check
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) on a failed login" \
                   || bad "bring-up returned 0 on a failed login"
[ ! -e "$TOK" ] && ok "token file REMOVED after the failed login" \
                || bad "token file SURVIVED a failed login — a push-capable credential left on the VM"
case "$BR_OUT" in
  *"gh auth failed"*) ok "the failure names the login that failed" ;;
  *) bad "the failure does not name the login — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness on a failed login" ;;
  *) ok "never claims CELL READY on a failed login" ;;
esac

# ── 2) NON-VACUITY: the clean path still works, and really deletes a present token ───────────────
say_case "clean run (must NOT be broken by the cleanup)"
printf '%s\n' "$TOK_BODY" > "$TOK"
# The probe count is part of the contract: a healthy box makes TWO model calls — the isolated
# PROVIDER verdict and one layer-loaded turn — and the layer check must NOT be retried when it
# answers. A regression that re-runs the layer probe (or drops either one) shows up here.
PI_CALLS="$T/pi-calls.log"; : > "$PI_CALLS"
PI_STUB_LOG="$PI_CALLS" br ok normal --check
[ "$(grep -c . "$PI_CALLS")" -eq 2 ] && ok "a healthy run makes exactly 2 model calls (isolated verdict + one layer turn)" \
  || bad "a healthy run made $(grep -c . "$PI_CALLS") model calls, expected 2 (isolated provider verdict + one layer-loaded turn, no retry on success)"
[ "$BR_RC" -eq 0 ] && ok "bring-up still exits 0 on a clean run" \
                   || bad "clean run FAILED (rc=$BR_RC): $BR_OUT"
grep -qxF "ExecStart=/bin/bash $T/home/.eldato-orchestrator.service.pin-exec.sh start" \
  "$T/systemd-units/eldato-orchestrator.service" \
  && ok "bring-up installs the pin-following controller entrypoint" \
  || bad "bring-up failed to install a pin-following controller entrypoint"
case "$BR_OUT" in
  *"the extension layer answers a lane-shaped turn"*) ok "the layer-loaded turn is measured and reported (the detector is live on a healthy box)" ;;
  *) bad "a clean run never reports the layer-loaded turn — the layer detector is inert: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"research MISSING_ENV"*) ok "non-interactive Pi reports missing Perplexity credential" ;;
  *) bad "expected a missing-env finding from the Pi process" ;;
esac
case "$BR_OUT" in
  *"research network: api.perplexity.ai reachable"*) ok "Perplexity reachability is measured independently" ;;
  *) bad "expected an independent Perplexity network result" ;;
esac
# ... and it must be measured AFTER the layer is provisioned. The first `--check` on a cell installs
# it, and a layer probe that ran before that install would measure an EMPTY extension set and certify
# a layer it never saw (the false PASS this PR exists to remove).
install_ln="$(printf '%s\n' "$BR_OUT" | grep -n 'installing it from' | head -1 | cut -d: -f1)"
layer_ln="$(printf '%s\n' "$BR_OUT" | grep -n 'the extension layer answers a lane-shaped turn' | head -1 | cut -d: -f1)"
if [ -n "$install_ln" ] && [ -n "$layer_ln" ] && [ "$layer_ln" -gt "$install_ln" ]; then
  ok "the layer is measured AFTER it is installed (line $layer_ln > install line $install_ln)"
else
  bad "the layer turn is measured BEFORE the layer is installed (install line='$install_ln', layer line='$layer_ln') — a first bring-up would certify a layer it has not installed yet"
fi
case "$BR_OUT" in
  *"CELL READY"*) ok "a clean run still reaches CELL READY" ;;
  *) bad "a clean run no longer reaches CELL READY — output: $BR_OUT" ;;
esac
# ⛔ THE FIXTURE'S OWN PRECONDITION, ASSERTED (#3900). The install verdict requires the unit's MainPID to be a
# LIVE process, so the shim must model one. Without this row a regression to a literal pid reddens the shard
# with twenty "clean run FAILED (rc=1)" arms whose cause — a dead MainPID — is named in NO assertion, which is
# exactly how this shard was red on CI before the fix. It asks the SHIM for the answer (not the pid file the
# shim wrote), so it grades what the installer will actually read: revert either half — `echo "MainPID=1234"` in
# the read arm, or a `start` arm that records no live process — and this row goes red on its own.
_ans="$("$SYSTEMCTL" show -p MainPID eldato-orchestrator.service 2>/dev/null || true)"
_upid="${_ans#MainPID=}"
case "${_upid:-}" in
  ''|*[!0-9]*)
    bad "the systemctl shim answers no numeric MainPID (got '${_ans:-<nothing>}') — the install verdict requires a LIVE MainPID, so every install arm is now decided by the host's process table (#3900)" ;;
  *)
    if kill -0 "$_upid" 2>/dev/null && [ "$(ps -o comm= -p "$_upid" 2>/dev/null)" = sleep ]; then
      ok "the systemctl shim's MainPID ($_upid) is a LIVE process — the install verdict's live-pid leg is graded by a live pid, not by the host"
    else
      bad "the systemctl shim's MainPID $_upid is NOT a live sleep, so the install verdict is graded by the HOST's process table rather than by this fixture (#3900)"
    fi ;;
esac
[ ! -e "$TOK" ] && ok "token file removed on the success path (as before the fix)" \
                || bad "token file SURVIVED a successful run"
# #1987 — the machine-global package caches are REPORTED by --check, so a growing disk is visible
# BEFORE it stops dispatch (measured: pi-cell-3 refused every dispatch at 258MB free while a 7.1GB
# ~/.cache/uv went unreported). Report-only by design: a cache over its bound must not refuse a
# cell that has room, so this asserts the LINE, not a failure.
case "$BR_OUT" in
  *"caches:"*) ok "bring-up REPORTS the machine-global package caches (#1987)" ;;
  *) bad "bring-up does not report the package caches — a disk sink is invisible again (#1987): $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"per cache, source "*) ok "the cache report carries the bound AND where it came from (an operator can see what 'too big' means, and whether the plist or this environment set it)" ;;
  *) bad "the cache report does not name the bound and its source: $BR_OUT" ;;
esac

# #2032 — the disk reaper is SCHEDULED by the bring-up, not merely reported. Disk exhaustion is the
# second reason cells stopped working: at ~97% used a controller still beats and every dispatch is
# refused, so a report-only check leaves the box to die on a clock.
case "$BR_OUT" in
  *"disk reaper scheduled"*) ok "bring-up INSTALLS and reports the disk reaper timer (#2032)" ;;
  *) bad "bring-up does not schedule the disk reaper — the sinks are unbounded again: $BR_OUT" ;;
esac
# #2416 — harness ACTIVATION is scheduled by the same pass, and the bring-up refuses `CELL READY`
# without it. A cell that runs whatever code it had at its last start is the drift the pass exists to
# stop, and this step was the only one whose failure mode (an unscheduled clock) is invisible in
# `status`: the box looks healthy and simply stops receiving every merged harness fix.
case "$BR_OUT" in
  *"harness activation scheduled"*) ok "bring-up INSTALLS and reports the harness-apply timer (#2416)" ;;
  *) bad "bring-up does not schedule harness activation — the cell will run stale code: $BR_OUT" ;;
esac
# #3372 — the per-lane test-DB reaper is SCHEDULED, and the bring-up REFUSES rather than skipping. The
# measured defect is the one this whole class is about: the reaper was built, tested, documented and
# never invoked, so 51 `fdb-lane-*` containers accumulated over 7 days while everything read healthy.
case "$BR_OUT" in
  *"lane container reaper scheduled"*) ok "bring-up INSTALLS and reports the lane-container-reap timer (#3372)" ;;
  *) bad "bring-up does not schedule the lane container reaper — leaked per-lane test DBs accumulate again: $BR_OUT" ;;
esac
if [ -f "$T/systemd-units/eldato-lane-container-reap.timer" ]; then
  ok "the lane-container-reap timer unit was rendered and installed"
else
  bad "no lane-container-reap timer unit was installed under $T/systemd-units"
fi
if grep -q -- '--apply' "$T/systemd-units/eldato-lane-container-reap.service" 2>/dev/null; then
  ok "the installed lane-container-reap pass is ARMED (--apply), as #3372 instructs"
else
  bad "the lane-container-reap unit is not armed — a dry-run schedule reaps nothing"
fi
case "$(sed -n 's|^ExecStart=/bin/bash \(.*\) --apply$|\1|p' "$T/systemd-units/eldato-lane-container-reap.service" 2>/dev/null | head -1)" in
  "$T"/home/*) ok "and it runs the FARMED reaper under the one home, not a checkout a reaper may reclaim (#2697)" ;;
  *) bad "the lane-container-reap ExecStart is not the farmed copy under the one home: $(grep -h '^ExecStart' "$T/systemd-units/eldato-lane-container-reap.service" 2>/dev/null || echo 'no unit at all')" ;;
esac
if [ -f "$T/systemd-units/eldato-harness-apply.timer" ]; then
  ok "the harness-apply timer unit was rendered and installed"
else
  bad "no harness-apply timer unit was installed under $T/systemd-units"
fi
if grep -q 'ExecStart=/bin/bash .*harness-apply-pass.sh' "$T/systemd-units/eldato-harness-apply.service" 2>/dev/null; then
  ok "and it runs the pass, not the scheduler's own copy of the logic"
else
  bad "the harness-apply unit does not name the pass"
fi
if [ -f "$T/systemd-units/eldato-disk-reaper.timer" ]; then
  ok "the timer unit was rendered and installed"
else
  bad "no timer unit was installed under $T/systemd-units"
fi
if grep -q -- '--apply' "$T/systemd-units/eldato-disk-reaper.service" 2>/dev/null; then
  ok "the installed pass is ARMED (--apply), as this feature was instructed to be"
else
  bad "the installed unit is not armed — it would only ever report"
fi
if grep -q 'Environment=DISK_REAPER_REPOS=' "$T/systemd-units/eldato-disk-reaper.service" 2>/dev/null; then
  ok "the unit carries the repos the venv/worktree classes scan"
else
  bad "the unit carries no DISK_REAPER_REPOS — those classes would fail closed every hour"
fi

say_case "the reaper timer scans the CELL's own checkout, never an ambient \$REPO"
# ⛔ THIS IS THE ARM THAT PINS THE PRODUCT FIX (measured on a fresh CI runner, 2026-10-24). The installer
# falls back to ambient variables when nobody tells it which repo to scan — and it REFUSES outright when
# that fallback yields nothing, which withheld CELL READY on a box that had just cloned its checkout.
# The bring-up already KNOWS the checkout it verified, so it must say so; an ambient $REPO naming some
# OTHER checkout must not win. A decoy repo here makes the two answers DIFFERENT, which is what makes the
# assertion able to fail: without the fix the unit names the decoy.
git init -q "$T/decoy" >/dev/null 2>&1 || { echo "fixture: git init decoy failed" >&2; exit 1; }
git -C "$T/decoy" -c user.email=fixture@example.invalid -c user.name=fixture -c commit.gpgsign=false \
    commit -q --allow-empty -m decoy >/dev/null 2>&1 || { echo "fixture: decoy commit failed" >&2; exit 1; }
printf '%s\n' "$TOK_BODY" > "$TOK"
rm -f "$T/systemd-units/eldato-disk-reaper.service" "$T/systemd-units/eldato-disk-reaper.timer"
BR_AMBIENT_REPO="$T/decoy" br ok normal --check
case "$(cat "$T/systemd-units/eldato-disk-reaper.service" 2>/dev/null)" in
  *"DISK_REAPER_REPOS=$T/cell"*)
    ok "the installed unit scans the CELL's checkout the bring-up just verified" ;;
  *) bad "the installed unit does not scan the cell's checkout — $(grep -h 'DISK_REAPER_REPOS=' "$T/systemd-units/eldato-disk-reaper.service" 2>/dev/null || echo 'no unit at all')" ;;
esac
case "$(cat "$T/systemd-units/eldato-disk-reaper.service" 2>/dev/null)" in
  *"$T/decoy"*)
    bad "an ambient \$REPO($T/decoy) was scanned instead of the cell's own checkout — the reaper would reap a repo this cell does not own" ;;
  *) ok "an ambient \$REPO is NOT substituted for the cell's checkout" ;;
esac

# #2402 — the CONTROLLER is supervised by a service unit the bring-up INSTALLS and reads back. Without
# this the installer exists but nothing invokes it, so a rebuilt cell keeps the measured defect (the
# controller dies with the last tmux session) while the banner says CELL READY.
case "$BR_OUT" in
  *"controller supervised"*) ok "bring-up INSTALLS the controller service unit and reports it (#2402)" ;;
  *) bad "bring-up does not put the controller under a service — the installer is never invoked, so an empty box still loses its dispatcher: $BR_OUT" ;;
esac
if [ -f "$T/systemd-units/eldato-orchestrator.service" ]; then
  ok "the controller unit was rendered and installed"
  grep -qxF 'Restart=always' "$T/systemd-units/eldato-orchestrator.service" \
    && ok "the installed controller unit carries Restart=always (an orderly exit 0 is restarted)" \
    || bad "the installed controller unit does not carry Restart=always — the measured defect is re-shipped"
else
  bad "no controller unit was installed under $T/systemd-units"
fi
# ⛔ AND ITS ExecStart MUST BE A PATH THAT OUTLIVES THE LANE (agent-infra#2697). The bring-up prefers the
# LAYER's supervisor; when the layer IS a lane worktree that preference must be skipped, never rendered — a
# unit whose ExecStart a lane reap removes burns its start limit, converges to `failed` inside a minute, and
# nothing pages. This assertion is location-independent on purpose: on a durable checkout the layer path IS
# correct, and on a worktree the farm is.
case "$(sed -n 's|^ExecStart=/bin/bash \(.*\) start$|\1|p' "$T/systemd-units/eldato-orchestrator.service" 2>/dev/null | head -1)" in
  */.worktrees/*) bad "the controller unit's ExecStart is a LANE WORKTREE path — the measured #2697 defect, re-shipped: $(grep -h '^ExecStart' "$T/systemd-units/eldato-orchestrator.service")" ;;
  '') bad "the controller unit carries no readable ExecStart — cannot tell what this box would boot" ;;
  *) ok "the controller unit's ExecStart is not a lane worktree — it survives the lane that installed it" ;;

esac

# ⛔ AND WITH NO FARM THE RUN MUST EITHER REFUSE OR ARM SOMETHING DURABLE — NEVER A TRANSIENT PATH.
# This is the discriminating half of the arm above: a fixture that always has a farm would pass on pre-#2697
# code too (the pre-fix installer ignores ORCH_SUPERVISOR_PREFER and picks the farm), while the shape this
# fleet actually hit — install from a lane worktree with no farm — is exactly where the old code armed
# `/tmp/wt-*` as the boot entry point.
# ⛔ AND IT IS NOT THE LITERAL "MUST REFUSE" (re-review P1). The installer's fourth candidate is the copy
# BESIDE ITSELF, so on a DURABLE checkout — which is what CI checks out (`/home/runner/work/…`) — that
# candidate is legitimately durable and the install must succeed; an arm asserting a refusal would go red on
# the durable-checkout leg CI itself runs. So this arm asserts the SHAPE property instead of a refusal.
#
# ⛔ THE SHAPES, NOT A PREFIX LIST (re-review P2). This arm used to red any `/tmp/*`, `/var/tmp/*`, `/run/*`
# ExecStart — which contradicts the installer's own contract and is a FALSE RED on the fleet's real deployment
# shape: a PRIMARY clone under `/tmp` (`/tmp/cell-ai`) and a harness pin under `/tmp/cell-home` are both
# explicitly ADMITTED (install-controller-service.test.sh §P7(b) and §P4 assert exactly that). The property
# this arm can hold on every box is the one the installer enforces: no lane-scratch shape, no empty entry.
# The installer already refused every non-durable path, so re-deriving durability here would be a second
# implementation of the rule — the class the installer's own header forbids.
FARMED_SUP="$T/home/.pi/agent/scripts/cloud-cell-supervisor.sh"
mv -f "$FARMED_SUP" "$FARMED_SUP.aside" 2>/dev/null
rm -f "$T/systemd-units/eldato-orchestrator.service"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
if [ -f "$T/systemd-units/eldato-orchestrator.service" ]; then
  case "$(sed -n 's|^ExecStart=/bin/bash \(.*\) start$|\1|p' "$T/systemd-units/eldato-orchestrator.service" 2>/dev/null | head -1)" in
    */.worktrees/*|/tmp/wt-*|/tmp/cell-wt-*|/tmp/base-*|'') bad "with no farm the bring-up armed an ExecStart a lane removal takes — the #2697 defect, re-shipped: $(grep -h '^ExecStart' "$T/systemd-units/eldato-orchestrator.service")" ;;
    *) ok "with no farm the bring-up armed only a path a cleaning SURVIVES (this checkout is durable, so the beside-the-layer candidate is real)" ;;
  esac
else
  [ "$BR_RC" -ne 0 ] && ok "with no farm the bring-up REFUSED to supervise the controller from a transient checkout (rc=$BR_RC)" \
                     || bad "the bring-up returned 0 with no controller unit installed and no durable supervisor — an unsupervised controller"
  ok "…and it wrote NO unit (fail-closed, never a half-install)"
fi
mv -f "$FARMED_SUP.aside" "$FARMED_SUP" 2>/dev/null
rm -f "$T/systemd-units/eldato-orchestrator.service"

say_case "a cell whose CONTROLLER cannot be supervised is refused (not certified)"
# A REAL installer that fails is the shape: the fix must not be "install it, ignore the exit code".
printf '%s\n' '#!/bin/sh' 'echo "installer: no service manager available" >&2' 'exit 1' > "$T/broken-controller-installer.sh"
chmod +x "$T/broken-controller-installer.sh"
printf '%s\n' "$TOK_BODY" > "$TOK"
CONTROLLER_SERVICE_INSTALLER="$T/broken-controller-installer.sh" br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero when the controller service cannot be installed (rc=$BR_RC)" \
                   || bad "bring-up returned 0 with an unsupervised controller"
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness on a cell whose controller has nothing above it" ;;
  *) ok "does not claim CELL READY when the controller is unsupervised" ;;
esac
rm -f "$T/broken-controller-installer.sh"

say_case "a cell whose reaper timer cannot be ENABLED is refused (not certified)"
printf '%s\n' "$TOK_BODY" > "$TOK"
SYSTEMCTL_STUB_MODE=fail br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero when the timer cannot be enabled (rc=$BR_RC)" \
                   || bad "bring-up returned 0 with an un-armable timer"
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness on a cell whose disk reaper is not scheduled" ;;
  *) ok "does not claim CELL READY when the reaper is unscheduled" ;;
esac

# ── 2a) the provider CREDENTIAL STORE (agent-infra#2024) ────────────────────────────────
# MEASURED 2026-11-05 on all five cells: `~/.pi/agent/auth.json` was `{}` (2 bytes), and every launch
# that did not source keys.env printed `Use /login …` / `No API key found for deepseek` and exited in
# ~8 s — a ~300-byte log and no process, which a launch verifier reads as "ran" (seven lanes on one
# box were all recorded as launched and all dead). The store is the ONLY source that survives a
# launch which sources nothing, so the bring-up materialises it — FROM THE BOX'S OWN keys.env, never
# from the checkout or a template (the decision at cell-install.sh:125 / auto-sync.ts:20 is about
# COPYING and SYNCING; this is materialisation of a secret already on the box).
# The fixtures below pin all four arms: materialise, report it as a REPAIR, REFUSE without a key,
# and never overwrite what is already there.
say_case "the provider credential store: materialised from keys.env, refused without one"
AUTH="$T/home/.pi/agent/auth.json"
# (a) An EMPTY home and a keys.env carrying DEEPSEEK_API_KEY: the store must be materialised — and the
# run must say so as a REPAIR. Self-contained on purpose: the earlier cases in this file already
# brought the cell up, so the store may exist by now, and an arm that asserted on their state would
# pass for the wrong reason (and would silently stop testing the repair).
rm -f "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ -s "$AUTH" ] && ok "--check materialised the provider store from keys.env (\$HOME/.pi/agent/auth.json exists)" \
               || bad "--check left the provider store EMPTY on a cell that cannot then run a lane"
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "…holding the key keys.env carried, in pi's own shape ({\"provider\":{\"type\":\"api_key\",\"key\":…}})" \
  || bad "the store does not hold the deepseek key from keys.env (got: $(jq -c . "$AUTH" 2>/dev/null))"
[ "$(jq -r '.deepseek.type // ""' "$AUTH" 2>/dev/null)" = "api_key" ] \
  && ok "…typed api_key, which is what pi resolves a stored credential from" \
  || bad "the store entry is not typed api_key — pi would not resolve it"
mode="$(ls -l "$AUTH" 2>/dev/null | awk '{print $1}')"
case "$mode" in
  -rw-------*) ok "…mode 600 (it is a credential, not a config file)" ;;
  *)           bad "the provider store is $mode, not 600 — a cell-local secret is readable by anyone on the box" ;;
esac
case "$BR_OUT" in
  *"REPAIRED provider store"*) ok "the materialisation is REPORTED as a REPAIR by name (never silent)" ;;
  *) bad "the store was written silently — an operator must not have to diff the box to learn a secret was minted" ;;
esac
case "$BR_OUT" in
  *"not a copy"*) ok "…and says what it is NOT (a copy from a checkout), which is the recorded decision it must not reverse" ;;
  *) bad "the repair line does not distinguish materialising a local secret from copying one from the repo" ;;
esac

# (b) A store this script cannot parse is the cell's IDENTITY: it is REFUSED, never replaced.
printf 'not json at all\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "an unreadable provider store REFUSES the cell (rc=$BR_RC)" \
                   || bad "bring-up certified a cell whose credential store it cannot read"
[ "$(cat "$AUTH")" = "not json at all" ] \
  && ok "…and the unreadable file was left BYTE-IDENTICAL (the cell's identity is never clobbered)" \
  || bad "the bring-up REPLACED a store it could not read — credentials it does not understand were destroyed"
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness over a store it could not read" ;;
  *) ok "does not claim CELL READY over an unreadable store" ;;
esac

# (c) NO key anywhere: the refusal, and NO store written. An AMBIENT key is present here on purpose —
# it is not a source (the image pre-sets a STALE one, and an ambient export does not reach a lane at
# all), so a bring-up that materialised from it would mint a store pi accepts and the provider rejects.
rm -f "$AUTH"
printf 'MAX_LANES=4\n' > "$T/keys-nokey.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-nokey.env" BR_EXTRA_ENV="DEEPSEEK_API_KEY=sk_ambient_decoy" br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "an empty store with no provider key in keys.env REFUSES the cell (rc=$BR_RC)" \
                   || bad "bring-up GUESSED: it certified a cell whose store it could not materialise"
[ ! -e "$AUTH" ] && ok "…and no store was written (a guessed store is worse than none)" \
                 || bad "a store appeared with no keys.env key to build it from — something guessed"
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness with no provider credential anywhere" ;;
  *"CREDENTIAL STORE"*) ok "the refusal NAMES the credential store, not just 'probe failed'" ;;
  *) bad "the refusal does not name the store — an operator would hunt the provider instead: $BR_OUT" ;;
esac

# (d) MERGE, NOT REPLACE (+ the second home, #2916/#2147). The cell home already holds an entry this
# script knows nothing about; the account home has no store at all. A repair must keep the first and
# materialise the second — and the ACCOUNT home (passwd record, pinned here by CELL_ACCOUNT_HOME) is
# the home lanes do NOT run under.
printf '{"zai":{"type":"api_key","key":"sk_keep_me"}}\n' > "$AUTH"
mkdir -p "$T/otherhome"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_EXTRA_ENV="CELL_ACCOUNT_HOME=$T/otherhome" br ok normal --check
[ "$(jq -r '.zai.key // ""' "$AUTH" 2>/dev/null)" = "sk_keep_me" ] \
  && ok "an entry the bring-up did not write is PRESERVED across the repair (merge, never replace)" \
  || bad "the repair DROPPED an existing entry — the cell's identity was overwritten"
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "…and the carried provider was ADDED beside it" \
  || bad "the repair did not add the keys.env provider to a store that lacked it: $(jq -c . "$AUTH" 2>/dev/null)"
[ "$(jq -r '.deepseek.key // ""' "$T/otherhome/.pi/agent/auth.json" 2>/dev/null)" = "fake" ] \
  && ok "the ACCOUNT home's store was materialised too (both homes — a lane and an operator read different ones)" \
  || bad "only ONE home was repaired: 'HOME=<account> pi' still answers 'No API key found'"

# (f) THE SOURCE IS keys.env, NOT THE ENVIRONMENT — and the arm has to be built so it can TELL.
# An earlier version exported an ambient DEEPSEEK_API_KEY and asserted the store got keys.env's value
# — which was vacuous: sourcing keys.env OVERWRITES the ambient variable, so BOTH implementations
# print the same thing. Here keys.env carries no deepseek key at all and the ambient decoy is the
# only one in the process: a repair that read the environment would write it, and this asserts it
# does not (it must refuse instead).
rm -f "$AUTH"
printf 'ANTHROPIC_API_KEY=\n' > "$T/keys-nodeepseek.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-nodeepseek.env" BR_EXTRA_ENV="DEEPSEEK_API_KEY=sk_ambient_decoy" br ok normal --check
if [ ! -e "$AUTH" ] || [ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" != "sk_ambient_decoy" ]; then
  ok "an AMBIENT-only key is never materialised into the store (keys.env is the only source)"
else
  bad "the store carries the AMBIENT value — the repair reads the environment, which is not a source"
fi
[ "$BR_RC" -ne 0 ] \
  && ok "…and the run REFUSES rather than certifying a box whose only key is ambient" \
  || bad "the bring-up certified a cell whose credential exists only in the operator's shell"

# (f) A WHITESPACE-ONLY store is `{}` wearing spaces: pi throws on it, so it needs repair — and the
# writer must REPLACE it, not write THROUGH it. `jq '.[$p]=…' <whitespace file>` reads NO input, emits
# nothing and exits 0, so a writer that trusts that would truncate the store to 0 bytes and report a
# repair that did not happen (measured).
printf '   \n\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "a WHITESPACE-ONLY store is replaced by a real one (not truncated to 0 bytes by a no-input jq)" \
  || bad "the whitespace-only store was not repaired — the box still cannot authenticate: $(wc -c < "$AUTH" 2>/dev/null) bytes"

# (g) AN EXISTING CREDENTIAL OF ANOTHER TYPE IS NEVER REPLACED. pi's oauth records carry a refresh
# token this script could not recreate; overwriting one would destroy the cell's identity (the
# decision at cell-install.sh:125), which the repair's own comment says it protects.
printf '{"anthropic":{"type":"oauth","access":"acc-tok","refresh":"ref-tok","expires":9999999999}}\n' > "$AUTH"
printf 'ANTHROPIC_API_KEY=sk_from_env\nDEEPSEEK_API_KEY=fake\n' > "$T/keys-oauth.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-oauth.env" br ok normal --check
[ "$(jq -r '.anthropic.type // ""' "$AUTH" 2>/dev/null)" = "oauth" ] \
  && ok "an existing 'anthropic' OAUTH entry is PRESERVED (merge, never replace)" \
  || bad "the repair REPLACED an oauth credential with an api_key one — a refresh token it could never recreate is gone"
[ "$(jq -r '.anthropic.refresh // ""' "$AUTH" 2>/dev/null)" = "ref-tok" ] \
  && ok "…including its refresh token" \
  || bad "the oauth entry's refresh token did not survive the repair"
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "…while the provider that had no entry was added" \
  || bad "the repair skipped the provider it should have added: $(jq -c . "$AUTH" 2>/dev/null)"

# (h) A BLANK assignment is not a key. `DEEPSEEK_API_KEY=` in keys.env is a placeholder, and
# materialising it mints a store pi accepts and the provider rejects — so the bring-up must NOT write
# one, and must REFUSE.
rm -f "$AUTH"
printf 'DEEPSEEK_API_KEY=\n' > "$T/keys-blank.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-blank.env" br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "a BLANK provider key in keys.env REFUSES the cell (rc=$BR_RC)" \
                   || bad "bring-up certified a cell whose only key is a blank placeholder"
[ ! -e "$AUTH" ] && ok "…and wrote NO store (a blank key is not materialised)" \
                 || bad "a store was written from a blank assignment: $(jq -c . "$AUTH" 2>/dev/null)"
case "$BR_OUT" in
  *"its value is EMPTY"*) ok "…naming the blank assignment rather than the provider" ;;
  *) bad "the blank-key refusal does not say the value was empty: $BR_OUT" ;;
esac

# (i) (superseded by (j3) below: a `key` a lane cannot READ is now REPAIRED in place rather than
# refused — the file is sound and one FIELD is wrong, so refusing it would be a false block. The
# refusal that remains is for a shape this script will not rewrite at all, pinned in (i2).)
# (i2) AN `oauth` ENTRY IS NEVER TOUCHED, and it is not counted as a repair this script can make: it
# carries a refresh token it could not recreate, so the bring-up refuses and names the file.
printf '{"deepseek":{"type":"oauth","access":"","refresh":"","expires":9}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "an oauth entry this script will not rewrite REFUSES the cell (rc=$BR_RC)" \
                   || bad "bring-up certified a box whose only credential it cannot judge"
[ "$(jq -r '.deepseek.type // ""' "$AUTH" 2>/dev/null)" = "oauth" ] \
  && ok "…and the oauth record is left untouched (a refresh token it could not recreate)" \
  || bad "the bring-up overwrote an oauth record"
case "$BR_OUT" in
  *"will not rewrite"*) ok "…naming it as a shape the script will not judge or replace" ;;
  *) bad "the oauth refusal does not say what it will not do: $BR_OUT" ;;
esac

# (j) AN INVALID ENTRY FOR ANOTHER PROVIDER IS NOT A REFUSAL — and this arm is why the ORACLE matters.
# A lane boots `AuthStorage`, whose `parseStorageData` is a plain `JSON.parse` that does NOT validate
# entries (measured: `read("deepseek")` on this exact file returns the good key). The strict validator
# is `ReadOnlyAuthStorage`, used only by `pi auth --no-refresh`. Refusing this file was a FALSE BLOCK
# on a box whose lanes run; the CLI-invalid entry is reported instead, and the file is not rewritten.
printf '{"deepseek":{"type":"api_key","key":"sk_ok"},"openai":false}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(cat "$AUTH")" = '{"deepseek":{"type":"api_key","key":"sk_ok"},"openai":false}' ] \
  && ok "a CLI-invalid entry for ANOTHER provider is left BYTE-IDENTICAL (not this script's to rewrite)" \
  || bad "the bring-up rewrote an entry it does not own"
case "$BR_OUT" in
  *"the pi CLI would reject"*) ok "…and it is REPORTED (a lane is unaffected; 'pi auth' is not)" ;;
  *) bad "a CLI-invalid entry for another provider is silent: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"pi REJECTS"*|*"NO provider in this file can authenticate"*)
    bad "the run still claims pi cannot read the file — that is the CLI validator's rule, not a lane's" ;;
  *) ok "…and the run does not claim the file is unreadable to pi" ;;
esac

# (j2) A TEMPLATE KEY is not a credential IN A CLEAN SHELL: `read()` resolves `$VAR` through the
# environment, and a cell lane is launched with no environment. The repair writes a LITERAL key and
# preserves the rest of the entry.
printf '{"deepseek":{"type":"api_key","key":"$DEEPSEEK_API_KEY","note":"keep-me"}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "a TEMPLATE key is replaced by the literal keys.env value (a clean-shell lane can use it)" \
  || bad "a template key survives as a template — a clean-shell lane cannot resolve it: $(jq -c . "$AUTH" 2>/dev/null)"
[ "$(jq -r '.deepseek.note // ""' "$AUTH" 2>/dev/null)" = "keep-me" ] \
  && ok "…and the entry's other fields are PRESERVED" \
  || bad "the repair dropped a field of the entry it merged into"

# (j3) A KEY pi CANNOT READ (`key: 123` makes a lane THROW on `read()`) is repaired IN PLACE — the key
# field is rewritten, nothing else is touched. Refusing the file instead would be a false block: the
# store is sound and one field is wrong.
printf '{"deepseek":{"type":"api_key","key":123,"note":"keep-me"}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "a non-string key is repaired in place (a lane would THROW on it)" \
  || bad "a non-string key survived — every lane read throws: $(jq -c . "$AUTH" 2>/dev/null)"
[ "$(jq -r '.deepseek.note // ""' "$AUTH" 2>/dev/null)" = "keep-me" ] \
  && ok "…preserving the entry's other fields" \
  || bad "the repair dropped a field of the entry it merged into"

# (k) A ROTATED KEY: the store WINS over keys.env (pi reads the store first), so a stale stored key
# shadows a good one and the probe 401s. The repair must not overwrite the credential, but it must
# SAY the store is what won — otherwise the operator is told to push a key that cannot take effect.
printf '{"deepseek":{"type":"api_key","key":"sk_stale_in_store"}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "sk_stale_in_store" ] \
  && ok "an existing stored key is NOT overwritten by the delivered one (a decision, not a repair)" \
  || bad "the repair overwrote an existing credential"
case "$BR_OUT" in
  *"DIFFERENT 'deepseek' key"*) ok "…and the SHADOW is reported by name, so a rotation is diagnosable" ;;
  *) bad "a stale stored key shadows keys.env silently — the operator would chase the wrong half: $BR_OUT" ;;
esac

# (l) AN UNLISTED LANE PROVIDER is DERIVED, not refused-on-unknown: `PI_LANE_PROVIDER=zai` +
# `ZAI_API_KEY` in keys.env must materialise a `zai` entry. A four-name table made both verbs unable
# to judge `zai` — the supervisor passed a keyless box and the bring-up prescribed an edit its loop
# would never read (review round 3).
rm -f "$AUTH"
printf 'ZAI_API_KEY=sk_zai_fixture\n' > "$T/keys-zai.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-zai.env" BR_EXTRA_ENV="PI_LANE_PROVIDER=zai" br ok normal --check
[ "$(jq -r '.zai.key // ""' "$AUTH" 2>/dev/null)" = "sk_zai_fixture" ] \
  && ok "an unlisted provider (zai) is materialised from its DERIVED variable (ZAI_API_KEY)" \
  || bad "PI_LANE_PROVIDER=zai was not materialised — the derived-variable path is broken: $(jq -c . "$AUTH" 2>/dev/null)"

# (m) THE KEY-QUESTION IS `read()`'s, NOT A SHAPE ALLOW-LIST. Measured against pi on this host:
# `!command` keys are EXECUTED, `$VAR` is resolved against the ENTRY's own `env` first, `$$`/`$!` are
# escaped literals, and a LITERAL key never consults `env` at all. Every one of those is a working
# credential, so the repair must not rewrite it — an earlier version classified them "not a
# credential" and replaced the key, destroying exactly what pi's docs recommend.
printf '{"deepseek":{"type":"api_key","key":"!printf %%s sk-from-op"}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = '!printf %s sk-from-op' ] \
  && ok "a '!command' key is NOT rewritten (pi executes it; this script cannot judge it offline)" \
  || bad "the repair overwrote a '!command' credential — pi runs that command to get the key"
[ "$BR_RC" -ne 0 ] \
  && ok "…and the cell is refused as \"does not rewrite\" (execution is how to settle it)" \
  || bad "the bring-up certified a box on the strength of a command key it never ran"

printf '{"deepseek":{"type":"api_key","key":"$DSK","env":{"DSK":"sk-env-scoped"}}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = '$DSK' ] \
  && ok "a \$VAR key the entry's OWN env supplies is left alone (pi resolves it there first)" \
  || bad "the repair overwrote a template the entry's own env satisfies"

printf '{"deepseek":{"type":"api_key","key":"sk-literal","env":null}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "sk-literal" ] \
  && ok "a literal key with an unusable env map is still a credential (env is never consulted for literals)" \
  || bad "a working literal credential was refused/rewritten because of an env field pi ignores for literals"

# (n) A STORE THE PROCESS CANNOT READ must never be REPLACED. `grep` fails identically on "no match"
# and on EACCES, so a stat/grep-based classifier calls a mode-000 store "empty" and writes over
# credentials it never saw (measured before this arm existed).
printf '{"openai":{"type":"oauth","access":"a","refresh":"r","expires":9},"deepseek":{"type":"api_key","key":"sk-good"}}\n' > "$AUTH"
chmod 000 "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "an UNREADABLE store REFUSES the cell (rc=$BR_RC)" \
                   || bad "bring-up certified a cell whose credential store it could not read"
chmod 600 "$AUTH"
[ "$(jq -r '.openai.access // ""' "$AUTH" 2>/dev/null)" = "a" ] \
  && ok "…and it was NOT replaced: the oauth record inside it is still there" \
  || bad "the bring-up REPLACED a store it could not read — a credential it cannot recreate is gone"

# (o) THE ESCAPED-LITERAL SHORTCUT WAS A FAIL-OPEN, and this arm is what keeps it closed. `$$DSK` is
# an escaped literal (pi yields the string "$DSK") — but `$$DSK$x` STARTS escaped and still carries an
# unresolved `$x`, and pi resolves that to NO KEY. A shortcut that returned "present" on the `$$`
# prefix certified such a box; measured against pi, then closed here.
printf '{"deepseek":{"type":"api_key","key":"$$DSK"}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = '$$DSK' ] \
  && ok "an ESCAPED literal ('\$\$DSK') is a credential and is left alone" \
  || bad "an escaped-literal key was rewritten — pi resolves it to a literal string"
# ⛔ NOT-REWRITTEN IS NOT ENOUGH: a classifier that regressed this to `other` would die WITHOUT
# touching the file and the arm above would stay green over a refused box.
# ⛔ NOT `BR_RC -eq 0`: the whole run also has to survive the LATER gates, and on a non-cell host the
# scheduled layer refuses for its own (documented) reasons — an arm keyed on rc would be measuring
# this host, not the store. The store verdict is asserted where it is printed.
case "$BR_OUT" in
  *"will not rewrite"*|*"holds no usable"*|*"could not be written"*)
    bad "an escaped literal was REFUSED by the store gate instead of accepted: $BR_OUT" ;;
  *) ok "…and the store gate CERTIFIED it (no refusal in the run, even where a later gate stops)" ;;
esac

printf '{"deepseek":{"type":"api_key","key":"$$DSK$x"}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "'\$\$DSK\$x' is REPAIRED (pi resolves it to no key at all — a shortcut would have certified it)" \
  || bad "an escaped prefix hid an unresolved variable: the box was certified on a key pi cannot yield"

# (p) A STORE WITH NOTHING IN IT must never draw a CLI-invalid report: the warn path once read its own
# first line off by one, so a fresh cell logged "the pi CLI would reject (empty)".
rm -f "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
for empty_shape in absent '{}' '   '; do
  case "$empty_shape" in
    absent) rm -f "$AUTH" ;;
    '{}')   printf '{}\n' > "$AUTH" ;;
    '   ')  printf '   \n\n' > "$AUTH" ;;
  esac
  printf '%s\n' "$TOK_BODY" > "$TOK"
  br ok normal --check
  case "$BR_OUT" in
    *"the pi CLI would reject"*) bad "an '$empty_shape' store was REPORTED as holding CLI-invalid entries: $BR_OUT" ;;
    *) ok "an '$empty_shape' store draws NO CLI-invalid report (the warn path reads the right line)" ;;
  esac
done
# …and the shape the delta's new clause names — an entry that is NOT an object — is reported and refused.
printf '{"deepseek":false}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "an entry that is not a JSON object REFUSES the cell (a lane reads no key from it)" \
                   || bad "a non-object entry was certified"
case "$BR_OUT" in
  *"will not rewrite"*) ok "…naming the shape it will not rewrite" ;;
  *) bad "the non-object refusal does not say what it will not do: $BR_OUT" ;;
esac

# (q) …while a store the CLI WOULD reject is reported — even though the lane path uses the key fine.
# `env: null` is INVALID to `ReadOnlyAuthStorage` (which validates the whole file) and ignored by a
# lane's `read()` for a literal. Both halves are asserted: the key survives AND the report fires.
printf '{"deepseek":{"type":"api_key","key":"sk-literal","env":null}}\n' > "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "sk-literal" ] \
  && ok "a literal key with env:null is NOT rewritten (pi ignores env for literals)" \
  || bad "the repair rewrote a working literal credential"
case "$BR_OUT" in
  *"the pi CLI would reject"*deepseek*) ok "…but the CLI-invalid entry IS reported (pi auth would refuse the file)" ;;
  *) bad "an entry the pi CLI rejects is silent — the one signal that says 'pi auth' will refuse: $BR_OUT" ;;
esac

# restore a healthy store for every arm after this block
rm -f "$AUTH"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check >/dev/null 2>&1
[ "$(jq -r '.deepseek.key // ""' "$AUTH" 2>/dev/null)" = "fake" ] \
  && ok "the fixture is healthy again for the sections below" \
  || bad "the fixture store was not restored — later sections would measure the wrong state"

# ── 2b) a cell that ALREADY carries the layer is a read-back, not a re-install (#1723) ───────────
# `--check` verifies first and only installs when the read-back refuses, so a re-run against a
# provisioned cell must not re-copy the layer. The discriminator is the installer's own mode
# banner: "mode=--verify" on the fast path, "mode=--install" if it re-installed.
say_case "second clean run — the layer is verified, not re-installed"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "the second clean run still exits 0" \
                   || bad "second clean run FAILED (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"mode=--install"*) bad "the second run RE-INSTALLED the layer instead of verifying it" ;;
  *"mode=--verify"*) ok "the second run certified the existing layer by reading it back (no install)" ;;
  *) bad "the second run never reported a verify of the layer — output: $BR_OUT" ;;
esac
[ ! -e "$TOK" ] && ok "the token is removed on the second run too" \
                || bad "token file SURVIVED the second clean run"

# ── 2c) a NOISY layer cannot turn a healthy provider into a provider failure (#2100) ─────────────
# Measured 2026-10-19 (#2100 — one box unusable while two ran lanes, the extension present on all
# three): the affected cell's `tortoise-capture` consumed the turn and every turn ended with
# banner-only output (259-262 B). The provider probe read `… | tail -3` of `pi -p` with the whole
# extension layer loaded, so those banner lines BECAME the answer and a healthy box was refused with
# `FATAL: provider probe failed` (`pi` returned LANE_READY once the extension was gone).
# The contract now: the PROVIDER verdict comes from the ISOLATED probe first (nothing in the layer
# can answer for it), and the layer-loaded turn is measured separately, twice. So a noisy layer
# cannot produce a provider failure — and it cannot certify the cell either, because a layer that
# produces no answer in two attempts IS a cell that cannot run a lane.
say_case "a noisy extension layer cannot produce a provider failure (#2100)"
# NON-VACUITY first: the fixture really is the measured shape — asked WITH the layer, it emits banner
# lines and no answer, which is exactly what used to be read as "the provider is broken".
probe_out="$(PATH="$STUB:$PATH" PI_STUB_MODE=noisy "$STUB/pi" -p --no-session \
              'Reply with exactly: LANE_READY' 2>&1)"
case "$probe_out" in
  *LANE_READY*) bad "the noisy fixture still answers — this case would pass for the wrong reason" ;;
  *) ok "the fixture reproduces the measured shape: banner-only output, no provider answer" ;;
esac
# ... and the OTHER half: the same fixture DOES answer when the probe isolates, which is what makes
# the verdict "the layer, not the provider" (and not "everything is broken").
probe_iso="$(PATH="$STUB:$PATH" PI_STUB_MODE=noisy "$STUB/pi" -p --no-session --no-extensions \
              'Reply with exactly: LANE_READY' 2>&1)"
case "$probe_iso" in
  *LANE_READY*) ok "the same fixture answers with extensions disabled — the layer is the culprit, provably" ;;
  *) bad "the fixture does not answer even in isolation — the attribution below would be vacuous" ;;
esac
printf '%s\n' "$TOK_BODY" > "$TOK"
PI_STUB_MODE=noisy br ok normal --check
case "$BR_OUT" in
  *"provider probe failed"*) bad "a NOISY layer turned a healthy provider into a provider failure — the probe is not isolated: $BR_OUT" ;;
  *) ok "the probe reports NO provider failure while the layer emits banner lines" ;;
esac
# The detector must be LIVE, not merely absent: the isolated probe proved the provider healthy, so the
# run has to NAME the layer and state that the provider is not the problem.
case "$BR_OUT" in
  *"the PROVIDER is healthy"*) ok "the failure states the provider is healthy (the layer is the culprit)" ;;
  *) bad "the layer swallowed the turn and the failure does not name the attribution: $BR_OUT" ;;
esac
[ "$BR_RC" -ne 0 ] && ok "the run FAILS on a layer that produces no answer (rc=$BR_RC)" \
                   || bad "the run reported success over a layer that cannot complete a turn"
case "$BR_OUT" in
  *"CELL READY"*) bad "CELL READY was claimed over a box whose turns produce no answer — the mirror false PASS" ;;
  *) ok "no readiness banner is claimed over a layer that cannot complete a turn" ;;
esac

# ── 2c1) the INSTRUCTION cannot satisfy either probe: no vacuous pass on the prompt text ─────────
# The instruction itself contains the token, so output that prints that line would answer the probe
# with no model call. The extractor refuses a byte-identical instruction line, so both probes read
# "no answer" and the run fails as a provider failure. DECLARED LIMIT (pinned by 2c1b, not asserted
# away): the refusal is exact-line only — any OTHER line carrying the token counts, so a wrapper that
# echoes the prompt inside a longer line would still answer for the model. Widening the refusal to
# close that re-opens the false negative 2c1b pins.
say_case "the instruction printed back cannot pass the probe (#2100)"
printf '%s\n' "$TOK_BODY" > "$TOK"
PI_STUB_MODE=instruction br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "the run FAILS when the only 'answer' is the instruction printed back" \
                   || bad "printing the instruction back satisfied the probe — vacuous pass"
case "$BR_OUT" in
  *"provider probe failed"*) ok "the printed-back instruction is reported as NO provider answer" ;;
  *) bad "the printed-back instruction was not classified as a missing answer: $BR_OUT" ;;
esac

# ── 2c1b) a VERBOSE answer still counts: the echo guard must stay narrow ─────────────────────────
# The mirror of 2c1. `grep -vF 'Reply with exactly'` (the first cut of the guard) discarded ANY line
# containing the phrase, so a model that wrapped the token in the instruction — a correct answer —
# read as "no answer" and a healthy box died with `FATAL: provider probe failed`. Only a
# BYTE-IDENTICAL line is refused now; this case goes red if the guard is ever widened back.
say_case "a verbose answer is still an answer (#2100)"
printf '%s\n' "$TOK_BODY" > "$TOK"
PI_STUB_MODE=verbose br ok normal --check
case "$BR_OUT" in
  *"provider probe failed"*) bad "a verbose-but-correct answer was read as no answer — the echo guard is too wide: $BR_OUT" ;;
  *) ok "a verbose answer (token wrapped in the instruction) is accepted" ;;
esac
[ "$BR_RC" -eq 0 ] && ok "the run still reaches a clean verdict on a verbose answer" \
                   || bad "the run FAILED on a verbose answer (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"CELL READY"*) ok "a verbose answer still reaches CELL READY" ;;
  *) bad "a verbose answer never reaches CELL READY — output: $BR_OUT" ;;
esac

# ── 2c1c) a KILLED layer probe is not blamed on an extension (#2100 review) ─────────────────────
# `timeout` kills the child at 120s and reports 124. The provider already answered in isolation, so
# the key is good and the call is what failed: reporting "find the extension and remove it" would
# send an operator to delete a healthy extension over a network flap — the same mis-attribution the
# provider-side arms exist to prevent.
say_case "a timed-out layer probe names the CALL, not an extension (#2100)"
printf '%s\n' "$TOK_BODY" > "$TOK"
PI_STUB_MODE=slowlayer br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "the run FAILS when the layer probe is killed on both attempts (rc=$BR_RC)" \
                   || bad "the run passed while the layer probe never completed"
case "$BR_OUT" in
  *"TIMED OUT after 120s"*) ok "the failure names the TIMEOUT (exit 124)" ;;
  *) bad "the timeout is not named — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"Find the extension"*) bad "a killed probe was blamed on an extension — the operator would delete a healthy one" ;;
  *) ok "the failure does not accuse an extension" ;;
esac

# ── 2c1d) a MIXED layer outcome must report both attempts, not claim a double timeout ──────────
# The reviewer's case: attempt 1 completes (banner-only, exit 0), attempt 2 is killed (124). Saying
# "timed out on both attempts" would be false about attempt 1 AND discard the banner it produced —
# the mis-attribution this PR exists to remove, mirrored.
say_case "a mixed layer outcome reports BOTH attempts, not a baseline-wide claim (#2100)"
printf '%s\n' "$TOK_BODY" > "$TOK"
: > "$T/mixed-attempts.cnt"
PI_STUB_COUNT="$T/mixed-attempts.cnt" PI_STUB_MODE=mixedlayer br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "the run FAILS on a mixed layer outcome (rc=$BR_RC)" \
                   || bad "the run passed while the layer never answered"
case "$BR_OUT" in
  *"on BOTH attempts"*) bad "a mixed outcome was reported as a double timeout — the completed attempt's evidence was discarded: $BR_OUT" ;;
  *) ok "the failure does not claim a double timeout" ;;
esac
case "$BR_OUT" in
  *"exits 0,124"*) ok "the per-attempt exits are reported (0,124)" ;;
  *) bad "the per-attempt exits are not reported — the evidence is lost: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"[attempt 1 exit 0]"*) ok "the completed attempt's own output is kept in the failure" ;;
  *) bad "the completed attempt's evidence is missing from the failure: $BR_OUT" ;;
esac

# ── 2c1e) the answer is read from the WHOLE stream, never from its last lines (#2100 review) ─────
# The measured defect was `pi -p … 2>&1 | tail -3`: whatever printed LAST became the answer. The
# two-probe split fixed the ATTRIBUTION, but nothing pinned the extractor's second half — every
# other fixture puts the answer on the LAST line (or omits it entirely), so re-adding `| tail -3`
# to either probe left this suite fully green while the answer sat above the window. The `trailing`
# fixture is the measured shape: the answer FIRST, then three banner lines a noisy layer wrote
# after it. It answers in BOTH modes, so a `tail` regression on the isolated probe reads as a
# provider failure and one on the layer probe blames a HEALTHY layer for swallowing the turn.
say_case "the answer is read from the WHOLE stream, not its last lines (#2100 review)"
# NON-VACUITY: the answer really is outside a 3-line tail of this fixture's output — a case whose
# answer happened to sit in the last three lines could not discriminate a `tail` regression at all.
trail_out="$(PATH="$STUB:$PATH" PI_STUB_MODE=trailing "$STUB/pi" -p --no-session \
              'Reply with exactly: LANE_READY' 2>&1)"
case "$trail_out" in
  *LANE_READY*) ok "the trailing fixture DOES answer — this case would pass for the wrong reason otherwise" ;;
  *) bad "the trailing fixture never answers, so the assertions below are vacuous" ;;
esac
case "$(printf '%s\n' "$trail_out" | grep -v '^[[:space:]]*$' | tail -3)" in
  *LANE_READY*) bad "the answer is still inside the last 3 lines — this fixture cannot discriminate a 3-line-tail regression" ;;
  *) ok "the answer sits ABOVE the last three lines (a 3-line tail window cannot see it)" ;;
esac
printf '%s\n' "$TOK_BODY" > "$TOK"
PI_STUB_MODE=trailing br ok normal --check
case "$BR_OUT" in
  *"provider probe failed"*) bad "a trailing banner after the answer became a PROVIDER failure — the probe still reads only the last lines: $BR_OUT" ;;
  *) ok "the isolated provider probe finds the answer with banner lines printed after it" ;;
esac
case "$BR_OUT" in
  *"provider call works (pi returned LANE_READY)"*) ok "the provider verdict is positive on a trailing-banner answer" ;;
  *) bad "the provider verdict was not positive although the answer was in the stream: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"produced no answer in two attempts"*)
    bad "a HEALTHY layer was blamed for swallowing the turn — the layer probe discarded the answer above its last lines: $BR_OUT" ;;
  *) ok "a trailing banner does not make a HEALTHY layer look like it swallowed the turn" ;;
esac
[ "$BR_RC" -eq 0 ] && ok "the run still exits 0 on an answer followed by banner lines (rc=$BR_RC)" \
                   || bad "a healthy box FAILED on an answer followed by banner lines (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"CELL READY"*) ok "a trailing-banner run still reaches CELL READY" ;;
  *) bad "a trailing-banner run never reaches CELL READY — output: $BR_OUT" ;;
esac

# ── 2c2) a BROKEN provider is still blamed on the provider, whatever the layer does ──────────────
# The two-probe contract must not turn a genuinely dead key into a layer finding. With the provider
# rejecting in EVERY mode (isolated included), the 401 arm is authoritative — this is the case that
# goes red if the isolated probe is ever demoted behind the layer probe or skipped.
say_case "a rejecting provider is still a provider failure, layer or no layer (#2100)"
printf '%s\n' "$TOK_BODY" > "$TOK"
PI_STUB_MODE=broken br ok normal --check
case "$BR_OUT" in
  *"provider key REJECTED (401)"*) ok "the run blames the PROVIDER when the key is rejected in every mode" ;;
  *) bad "a rejecting provider was not reported as a provider failure — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"the PROVIDER is healthy"*) bad "a dead key was mis-attributed to the extension layer" ;;
  *) ok "no layer attribution is emitted when the provider is the culprit" ;;
esac
[ "$BR_RC" -ne 0 ] && ok "the run FAILS on a rejecting provider" \
                   || bad "the run reported success over a rejecting provider"

# ── 2d) a cell that CARRIES the capture extension: the read-back fails, and --check NAMES it ────
# This is the provisioning half of #2100. The extension is still in the manifest ship-list, so a
# bare bringup re-ships it; the deny in cell-install.sh is what keeps it off the cell, and its
# `--verify` half must REFUSE a cell that carries it. `--check` used to DISCARD the verify output
# (`out` was overwritten by the install) — so the operator saw "the cell does not carry a current
# layer" and never the artifact that was wrong, while the next bringup put the extension back.
# The line below is the whole diagnosis, and it is asserted on its EXACT wording.
say_case "a cell carrying tortoise-capture fails the read-back, and --check names it (#2100)"
CAPTURE_LINE='capture extension present on a cell: it blocks session_start and corrupts the provider probe'
mkdir -p "$T/home/.pi/agent/extensions/tortoise-capture"
echo '// hand-pushed by the test' > "$T/home/.pi/agent/extensions/tortoise-capture/index.ts"
printf '%s\n' "$TOK_BODY" > "$TOK"
# This is a REPAIR of an already-provisioned cell, and the repair runs the real installer — so the home
# carries the pin such a cell carries (see repin_from_layer_checkout).
repin_from_layer_checkout
br ok normal --check
case "$BR_OUT" in
  *"$CAPTURE_LINE"*) ok "--check surfaces the (b) failure verbatim: $CAPTURE_LINE" ;;
  *) bad "--check never names the capture extension — the read-back's refusal is still swallowed: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"provider probe failed"*) bad "the run blamed the PROVIDER — the extension's banner corrupted the probe again" ;;
  *) ok "the failure is attributable to the extension (b), not to the provider probe" ;;
esac
[ ! -e "$T/home/.pi/agent/extensions/tortoise-capture" ] \
  && ok "the run REMOVED the extension (the deny repairs a cell that carries it, instead of certifying it)" \
  || bad "the capture extension SURVIVED the bringup — it would block every lane turn again"
[ "$BR_RC" -eq 0 ] && ok "readiness is reported only AFTER the read-back refused and the repair removed it" \
                   || bad "the run failed after the repair (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"CELL READY"*) ok "the repaired cell reaches CELL READY" ;;
  *) bad "the repaired cell never reaches CELL READY — output: $BR_OUT" ;;
esac
# ── 2c) the SCHEDULED layer (#1864): a cell that comes up has jobs that RUN ──────────────────────
# The measured defect was a whole layer that never reached the cells (10 plists, 0 live) and no
# instrument that said so. The acceptance is therefore a RUN, not a loaded unit or a present file:
# a stamp with an rc plus a fresh log line, produced by the job itself.
say_case "the scheduled layer is installed AND proven by a run (#1864)"
printf '%s\n' "$TOK_BODY" > "$TOK"
# Make the fixture job DUE again: it already ran on the earlier clean runs and its interval is an
# hour, so without clearing the stamp this case would assert on a job that had nothing to do — and
# pass for the wrong reason. (A never-run job is due immediately, which is the same path a fresh
# cell takes.)
rm -f "$T/schedule-marker" \
      "$T/home/.pi/agent/state/fleet-schedule/jobs/com.test.bringup-schedule.json"
br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "bring-up still exits 0 with the scheduled layer" \
                   || bad "bring-up FAILED on the scheduled layer (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"scheduled layer live: SCHEDULE VERIFIED"*) ok "it reports the scheduler's own verified verdict" ;;
  *) bad "no verified schedule verdict in the bring-up output — output: $BR_OUT" ;;
esac
[ -f "$T/schedule-marker" ] && ok "the declared job actually RAN during bring-up (its own marker exists)" \
                            || bad "no job ran — 'scheduled' would be believed, not proven"
log="$T/home/.pi/agent/state/fleet-schedule/logs/com.test.bringup-schedule.log"
grep -q 'fleet-schedule run com.test.bringup-schedule start' "$log" 2>/dev/null \
  && ok "the run left a fresh log line at $log" || bad "no run log line at $log"
[ ! -e "$TOK" ] && ok "the token is still removed on this path" || bad "token SURVIVED the scheduled-layer run"

# ── 2d) a scheduled layer that cannot be honoured REFUSES the cell ──────────────────────────────
# A "CELL READY" over a cell with no reaping/liveness/canary is the false PASS this whole script
# exists to remove, so a broken declaration must be fatal. The broken job's target does not exist —
# the same rule install-launchd.sh applies to a plist ("a dead job must never be installed").
say_case "a broken job declaration refuses the cell (no false CELL READY)"
BROKENDIR="$T/schedule-broken"
mkdir -p "$BROKENDIR"
printf '# fixture: nothing retired\n' > "$BROKENDIR/RETIRED"
cat > "$BROKENDIR/com.test.broken.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>Label</key><string>com.test.broken</string>
    <key>ProgramArguments</key>
    <array><string>/bin/sh</string><string>{{HOME}}/.pi/agent/scripts/cell-bringup-1864-missing.sh</string></array>
    <key>StartInterval</key><integer>3600</integer>
</dict>
</plist>
PLIST
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_OUT="$(PATH="$STUB:$PATH" \
          CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
          GH_TOKEN_FILE="$TOK" CURL_STUB_MODE=normal TEMPLATES_DIR="$BROKENDIR" \
          REPO_SLUG="daniel-ospina/tortoise" \
          bash "$BRINGUP" --check 2>&1)"
BR_RC=$?
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) on an unhonourable job set" \
                   || bad "bring-up returned 0 over a job set it could not schedule"
case "$BR_OUT" in
  *"broken target"*) ok "the failure names the broken target" ;;
  *) bad "the failure is not diagnosable — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness with no working scheduled layer" ;;
  *) ok "never claims CELL READY with a broken schedule" ;;
esac

# ── 3) an abort BEFORE check_gh is reached — the window the pre-fix code left open ───────────────
# The removal used to live INSIDE check_gh, and there was no trap, so a failure in check_tools or
# check_network left the pushed token on disk for as long as the VM existed.
say_case "abort between the push and check_gh (github unreachable)"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok fail --check
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) when github is unreachable" \
                   || bad "bring-up returned 0 with github unreachable"
case "$BR_OUT" in
  *"cannot reach github.com"*) ok "it died at check_network (check_gh was never reached)" ;;
  *) bad "did not fail at check_network — output: $BR_OUT" ;;
esac
[ ! -e "$TOK" ] && ok "token REMOVED although check_gh was never reached" \
                || bad "token SURVIVED an abort that happened before check_gh"

# ── 4) the non-`die` exit path: an unknown mode exits 2 ──────────────────────────────────────────
say_case "unknown mode (the exit-2 path, not a die)"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --bogus
[ "$BR_RC" -eq 2 ] && ok "bring-up exits 2 on an unknown mode" || bad "expected rc=2, got $BR_RC"
[ ! -e "$TOK" ] && ok "token REMOVED on the unknown-mode exit" \
                || bad "token SURVIVED the unknown-mode exit"

# ── 5) SIGTERM: the cleanup must RUN — the 143 alone is not the proof ──────────────────────────
say_case "SIGTERM while the run is in flight"
printf '%s\n' "$TOK_BODY" > "$TOK"
rm -f "$T/curl-started"
PATH="$STUB:$PATH" CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
  GH_TOKEN_FILE="$TOK" CURL_STUB_MODE=slow CURL_STUB_MARK="$T/curl-started" \
  REPO_SLUG="daniel-ospina/tortoise" \
  bash "$BRINGUP" --check > "$T/term.out" 2>&1 &
TERM_PID=$!
# Kill only once the script is provably in flight (the curl stub has started), so the TERM cannot
# land before the trap is installed — that race would fail a correct implementation.
i=0
while [ ! -e "$T/curl-started" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
if [ ! -e "$T/curl-started" ]; then
  bad "the script never reached check_network — cannot test SIGTERM"
  kill -TERM "$TERM_PID" 2>/dev/null
else
  kill -TERM "$TERM_PID" 2>/dev/null
fi
wait "$TERM_PID" 2>/dev/null; TERM_RC=$?
[ "$TERM_RC" -eq 143 ] && ok "the shell reports 143 on TERM" \
                       || bad "expected rc=143 after TERM, got $TERM_RC"
# The real contract is that the trap's cleanup RAN. 143 is a weak signal: an untrapped TERM reaches
# the parent as 143 as well, so the removal log and the token's absence are what this case pins.
case "$(cat "$T/term.out" 2>/dev/null)" in
  *"secret file removed: $TOK"*) ok "the EXIT trap's own cleanup ran on TERM (the real contract)" ;;
  *) bad "no removal log on TERM — the cleanup did not run" ;;
esac
[ ! -e "$TOK" ] && ok "token REMOVED on SIGTERM" || bad "token SURVIVED SIGTERM"

# ── 6) a removal that FAILS must be LOUD and must not report readiness ───────────────────────────
# The pre-fix `rm -f "$tokfile" && ok "token file removed"` printed NOTHING when rm failed, so a
# token that could not be removed fell straight through to the CELL READY banner.
# ⚠️ LIMIT: this case does NOT reproduce the pre-fix defect. The pre-fix script contains no
# GH_TOKEN_FILE at all (grep -c = 0 on 15ee52a's copy) and hardcodes /tmp/.gh-tok, so against that
# copy the case fails because the path is simply IGNORED, not because the removal failed. It is a
# contract test of the shipped implementation (fail-closed on a removal that fails); the
# reproduction of the defect is case 1. The same holds for the unreachable-parent case 8.
say_case "the token file cannot be removed (fail-closed, not fail-open)"
if [ "$(id -u)" = "0" ]; then
  skip "the token file cannot be removed — running as root, a mode-500 parent does not deny rm"
else
  mkdir -p "$T/ro"
  printf '%s\n' "$TOK_BODY" > "$T/ro/.gh-tok"
  chmod 500 "$T/ro"
  BR_OUT="$(PATH="$STUB:$PATH" \
            CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
            GH_TOKEN_FILE="$T/ro/.gh-tok" CURL_STUB_MODE=normal \
            REPO_SLUG="daniel-ospina/tortoise" \
            bash "$BRINGUP" --check 2>&1)"
  BR_RC=$?
  chmod 700 "$T/ro"
  [ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) when the token cannot be deleted" \
                     || bad "bring-up returned 0 with the token still on disk"
  case "$BR_OUT" in
    *"could not remove the token file"*) ok "the failure names the file that could not be removed" ;;
    *) bad "the failed removal is not reported — output: $BR_OUT" ;;
  esac
  [ "$(printf '%s\n' "$BR_OUT" | grep -c 'SECURITY:')" -eq 1 ] \
    && ok "the failure is reported exactly once (the pre-banner refusal and the EXIT trap do not double-report)" \
    || bad "the SECURITY report was duplicated or absent — output: $BR_OUT"
  case "$BR_OUT" in
    *"CELL READY"*) bad "CLAIMED readiness with the token still on disk (fail-open)" ;;
    *) ok "never claims CELL READY while the token is still on disk" ;;
  esac
  chmod 700 "$T/ro" 2>/dev/null
  rm -f "$T/ro/.gh-tok" 2>/dev/null
  rmdir "$T/ro" 2>/dev/null
fi

# ── 7) a keys.env that tries to DISARM the cleanup ──────────────────────────────────────────────
# $ENV_FILE is arbitrary shell, and the cleanup lives in a trap in the SAME shell that sources it.
# One line, `trap - EXIT`, removes the handler and the pushed token then outlives the run — the
# #1713 guard cannot see it (the file parses, and it does not end with a top-level exit), so the
# handlers must be (re-)asserted after the source.
say_case "keys.env disarms the cleanup with 'trap - EXIT'"
if [ -f "$T/keys-trap.env" ]; then :; fi
printf 'DEEPSEEK_API_KEY=fake\ntrap - EXIT\n' > "$T/keys-trap.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_OUT="$(PATH="$STUB:$PATH" \
          CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys-trap.env" \
          GH_TOKEN_FILE="$TOK" GH_STUB_MODE=fail CURL_STUB_MODE=normal \
          REPO_SLUG="daniel-ospina/tortoise" \
          bash "$BRINGUP" --check 2>&1)"
BR_RC=$?
[ "$BR_RC" -ne 0 ] && ok "bring-up still exits non-zero ($BR_RC) with the trap-disarming keys.env" \
                   || bad "bring-up returned 0 with a trap-disarming keys.env"
[ ! -e "$TOK" ] && ok "token REMOVED although keys.env ran 'trap - EXIT'" \
                || bad "token SURVIVED — keys.env disarmed the EXIT trap"

# ── 8) a token whose parent denies TRAVERSAL (stat cannot see it) ───────────────────────────────
# `[ -e ]`/`[ -f ]` are FALSE for a file under a directory with no +x — the same answer they give
# for an absent file. A cleanup that gates on that stat (the first version of this fix did)
# therefore skipped the removal, printed nothing, and reached CELL READY with the credential still
# on disk. `rm -f`'s own status is the fail-closed signal.
say_case "the token's parent denies traversal (present but unstatable)"
if [ "$(id -u)" = "0" ]; then
  skip "the token's parent denies traversal — running as root bypasses directory permission checks"
else
  mkdir -p "$T/nox"
  printf '%s\n' "$TOK_BODY" > "$T/nox/.gh-tok"
  chmod 400 "$T/nox"
  BR_OUT="$(PATH="$STUB:$PATH" \
            CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
            GH_TOKEN_FILE="$T/nox/.gh-tok" CURL_STUB_MODE=normal \
            REPO_SLUG="daniel-ospina/tortoise" \
            bash "$BRINGUP" --check 2>&1)"
  BR_RC=$?
  chmod 700 "$T/nox"
  [ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) when the credential cannot be reached" \
                     || bad "bring-up returned 0 for a token it could not even stat"
  case "$BR_OUT" in
    *"SECURITY:"*) ok "the unreachable credential is reported loudly" ;;
    *) bad "the unreachable credential was IGNORED silently — output: $BR_OUT" ;;
  esac
  [ "$(printf '%s\n' "$BR_OUT" | grep -c 'SECURITY:')" -eq 1 ] \
    && ok "reported exactly once (the refusal and the EXIT trap do not double-report)" \
    || bad "the SECURITY report was duplicated or absent — output: $BR_OUT"
  case "$BR_OUT" in
    *"CELL READY — all links verified"*) bad "CLAIMED readiness while the credential was still on disk (fail-open)" ;;
    *) ok "never claims CELL READY while the credential is still on disk" ;;
  esac
  [ -e "$T/nox/.gh-tok" ] && ok "the suite's fixture is still present (the failure was the script's)" \
                          || bad "the fixture vanished — the case did not test what it claims"
  rm -f "$T/nox/.gh-tok" 2>/dev/null
  rmdir "$T/nox" 2>/dev/null
fi

# ── 9) a SECOND signal while the cleanup is running must not abort it ────────────────────────────
# The EXIT trap IGNORES INT/TERM/HUP/PIPE for the duration of the cleanup. Without that, a second signal
# kills the shell mid-loop and the remaining secrets stay on disk — silently, because a survivor
# changes nothing the operator can see. The `rm` shim parks so the window is real, not theoretical.
# The discriminator is the trap's own REMOVAL LOG: a shell killed mid-cleanup never reaches it (the
# shim's child may still unlink the file), so asserting only the token's absence would pass for the
# wrong reason.
say_case "a second signal during the cleanup cannot abort it"
printf '%s\n' "$TOK_BODY" > "$TOK"
rm -f "$T/curl-started" "$T/rm-started"
PATH="$STUB:$PATH" CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
  GH_TOKEN_FILE="$TOK" CURL_STUB_MODE=slow CURL_STUB_MARK="$T/curl-started" \
  RM_STUB_SLOW=1 RM_STUB_MARK="$T/rm-started" \
  REPO_SLUG="daniel-ospina/tortoise" \
  bash "$BRINGUP" --check > "$T/twice.out" 2>&1 &
TWICE_PID=$!
i=0
while [ ! -e "$T/curl-started" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
kill -TERM "$TWICE_PID" 2>/dev/null   # signal 1 — kills the shell, which runs the EXIT trap
i=0
while [ ! -e "$T/rm-started" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
if [ ! -e "$T/rm-started" ]; then
  bad "the cleanup never started — the second-signal window could not be tested"
else
  kill -TERM "$TWICE_PID" 2>/dev/null # signal 2 — lands INSIDE the cleanup
fi
wait "$TWICE_PID" 2>/dev/null
case "$(cat "$T/twice.out" 2>/dev/null)" in
  *"secret file removed: $TOK"*) ok "the cleanup COMPLETED through the second signal (removal logged)" ;;
  *) bad "the cleanup was ABORTED by the second signal — nothing logged a removal" ;;
esac
[ ! -e "$TOK" ] && ok "the token is gone after the second signal" || bad "the token SURVIVED the second signal"

# ── 10) a DEAD STDOUT while the cleanup is running must not truncate it ──────────────────────────
# The cleanup LOGS every removal to stdout, and a log write to a pipe whose reader is gone raises
# SIGPIPE. If that signal is not ignored for the duration of the cleanup it kills the shell mid-loop
# and every registered secret AFTER the current one stays on disk — silently, because a survivor the
# operator is never told about changes nothing they can see. Reproduced on bash 3.2.57 with
# INT/TERM/HUP ignored and two registered secrets: A removed, B LEFT.
# ⚠️ This sources the SHIPPED definitions (only the final `main "$@"` line is stripped): the shipped
# CLI path registers exactly ONE secret, so a second entry cannot be exercised through it — and the
# file explicitly invites registering another. The cleanup code under test is the shipped cleanup.
say_case "a dead stdout during the cleanup cannot truncate it (two registered secrets)"
LIB="$T/bringup-defs.sh"
if [ "$(tail -n 1 "$BRINGUP")" != 'main "$@"' ]; then
  bad "the shipped entry point is no longer the last line — the definitions copy would run main"
else
  sed '$d' "$BRINGUP" > "$LIB"
  SEC_A="$T/tok/.gh-tok"; SEC_B="$T/tok/.second-tok"
  printf '%s\n' "$TOK_BODY" > "$SEC_A"
  printf '%s\n' "$TOK_BODY" > "$SEC_B"
  (
    GH_TOKEN_FILE="$SEC_A"     # what the lib's top-level `register_secret` picks up (entry 1)
    . "$LIB"
    register_secret "$SEC_B"   # entry 2
    exec 1> >(exec true)       # stdout becomes a pipe whose reader is about to be gone
    sleep 1                    # ...provably gone before the trap logs its first removal
    exit 0
  ) 2>/dev/null
  DEAD_RC=$?
  [ ! -e "$SEC_A" ] && ok "the FIRST registered secret was removed" \
                    || bad "the first registered secret SURVIVED the dead-stdout cleanup (rc=$DEAD_RC)"
  [ ! -e "$SEC_B" ] && ok "the SECOND registered secret was removed (the loop reached the end)" \
                    || bad "the second registered secret SURVIVED — a dead stdout truncated the cleanup (rc=$DEAD_RC)"
fi

# ── THE HARNESS PIN: a LINKED WORKTREE, or a refusal that names the path ────────────────────────
# MEASURED 2026-10-21 on two fresh boxes: `$HOME/harness` was a DIRECTORY OF SHA-NAMED SUBDIRECTORIES —
# copies, not worktrees — so the pin file named a path with no `.git` and no `orch-loop.sh` and every
# consumer read `pinned=none` WHILE a pin file existed. The box certified clean and could not run a
# controller. Both halves are pinned here: the refusal (naming the path, because the operator's next
# move depends on WHICH path is wrong) and the materialisation (a real worktree + the sha+timestamp
# record `cloud-cell-supervisor.sh status` reads).
say_case "the harness pin is a LINKED WORKTREE — a directory of sha-named copies is REFUSED, named"
PIN_ROOT="$T/home/harness"
# The measured shape: sha-named DIRECTORIES that are only copies. (They are not git worktrees, so
# `git -C <dir> rev-parse --git-dir` fails for each of them — that is the whole defect.)
rm -rf "$T/home/harness" "$T/home/.harness-path" "$T/home/.pi/agent/state/HARNESS-PIN"
mkdir -p "$PIN_ROOT/abc1234def567/scripts/orchestrator-harness"
printf '#!/bin/bash\n' > "$PIN_ROOT/abc1234def567/scripts/orchestrator-harness/orch-loop.sh"
printf '%s\n' "$PIN_ROOT/abc1234def567/scripts/orchestrator-harness" > "$T/home/.harness-path"
printf '%s\n' "abc1234def567" > "$T/home/.pi/agent/state/HARNESS-PIN" 2>/dev/null || {
  mkdir -p "$T/home/.pi/agent/state"; printf '%s\n' "abc1234def567" > "$T/home/.pi/agent/state/HARNESS-PIN"; }
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "bring-up REFUSES a pin root that is a directory of copies (rc=$BR_RC)" \
                   || bad "bring-up certified a box whose \$HOME/harness is not a worktree — the measured pinned=none state"
case "$BR_OUT" in
  *"$PIN_ROOT exists but is NOT a git worktree"*) ok "the refusal NAMES the path (the operator cannot fix a path nobody printed)" ;;
  *) bad "the refusal does not name \$HOME/harness — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED CELL READY over a box whose harness pin points at nothing" ;;
  *) ok "never claims CELL READY over a non-worktree pin root" ;;
esac
case "$BR_OUT" in
  *"mv '"*) ok "the refusal carries the remedy (move the impostor aside), not just the diagnosis" ;;
  *) bad "the refusal gives no remedy — output: $BR_OUT" ;;
esac

say_case "a GLOBAL GH_REPO pushed in keys.env is DROPPED and said out loud (#2235's class)"
# MEASURED 2026-10-21: a cell's keys.env exported GH_REPO=daniel-ospina/tortoise. `gh` honours GH_REPO as
# the DEFAULT repo for every command, so agent-infra rails on that box graded the TORTOISE repo and
# printed `ALREADY MERGED` over zero work. The box must not be refused for it (it is a provisioning
# detail, not a broken cell) — it must be NEUTRALISED, loudly, before anything reads a repo.
# (the pin root is reset to a GOOD shape first: the preceding case deliberately leaves an impostor
# there, and this case is about the env, not about the pin)
rm -rf "$T/home/harness" "$T/home/.harness-path" "$T/home/.pi/agent/state/HARNESS-PIN"
printf 'DEEPSEEK_API_KEY=fake\nexport GH_REPO=daniel-ospina/tortoise\n' > "$T/keys.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
case "$BR_OUT" in
  *"dropping GH_REPO='daniel-ospina/tortoise'"*) ok "the pushed global GH_REPO is dropped and NAMED (silent neutralisation would be a mystery)" ;;
  *) bad "bring-up did not report dropping a global GH_REPO — output: $BR_OUT" ;;
esac
[ "$BR_RC" -eq 0 ] && ok "the cell is NOT refused for a keys.env that carries GH_REPO (it is neutralised, not fatal)" \
                   || bad "bring-up refused a cell merely because keys.env exports GH_REPO (rc=$BR_RC): $BR_OUT"
printf 'DEEPSEEK_API_KEY=fake\n' > "$T/keys.env"

say_case "an OPERATOR-SHELL GH_REPO is DROPPED even when keys.env is ABSENT"
# The guard's own docstring claims it covers GH_REPO "from $ENV_FILE or the operator's shell". The
# first cut only ran it AFTER sourcing, and a missing keys.env is a supported non-fatal path — so on
# exactly the arm with no file to blame, an operator shell's sticky `GH_REPO` survived and every
# check below graded another repo. Nothing in the suite covered it: every `br …` case writes
# $T/keys.env first. Assert the DROP line, and the ORDERING, on the no-file arm.
# ⛔ THE PROVIDER KEY MUST COME FROM SOMEWHERE (measured on the CI runner, 2026-10-24): this arm used to
# rely on the CALLER's shell exporting it, so `ok: gh login` -- the first repo-reading check the ordering
# is anchored on -- never printed on CI and the assertion could not observe the claim it makes
# (`drop=3 check=none`), while passing on the author's box. The scenario it models is "the operator's
# shell carries the key, keys.env is absent", so the key is supplied the way that operator would: in the
# ENVIRONMENT (BR_EXTRA_ENV), never in the file this arm proves is absent. `br()` clears the ambient
# keys, so an arm that needs one asks for it by name.
rm -f "$T/absent.env"
BR_ENV_FILE="$T/absent.env" BR_GH_REPO="daniel-ospina/tortoise" BR_EXTRA_ENV="DEEPSEEK_API_KEY=fake" \
  br ok normal --check
case "$BR_OUT" in
  *"dropping GH_REPO='daniel-ospina/tortoise'"*) ok "the operator-shell GH_REPO is dropped and NAMED with keys.env ABSENT" ;;
  *) bad "with keys.env absent, bring-up did not drop an operator-shell GH_REPO — output: $BR_OUT" ;;
esac
drop_at="$(printf '%s\n' "$BR_OUT" | grep -n 'dropping GH_REPO' | head -1 | cut -d: -f1)"
check_at="$(printf '%s\n' "$BR_OUT" | grep -n 'ok: gh login' | head -1 | cut -d: -f1)"
[ -n "$drop_at" ] && [ -n "$check_at" ] && [ "$drop_at" -lt "$check_at" ] \
  && ok "the drop precedes the first repo-reading check (line $drop_at < $check_at)" \
  || bad "the GH_REPO drop did not precede the first repo-reading check (drop=${drop_at:-none} check=${check_at:-none}) — output: $BR_OUT"

say_case "a REPO set to an owner/name SLUG is REPORTED (the guard's own stated class)"
# The guard exists for "an operator who sets it to an owner/name slug gets a named refusal". The first
# cut tested `*/*` — and a slug CONTAINS a slash, so the one shape it was written for was accepted
# SILENTLY (an inert guard), while the warning that did fire described a bare name as a slug. Both
# halves are pinned here so neither direction can go vacuous: the slug must warn, an absolute path
# must stay silent.
printf 'DEEPSEEK_API_KEY=fake\nexport REPO=daniel-ospina/tortoise\n' > "$T/keys.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
case "$BR_OUT" in
  *"REPO='daniel-ospina/tortoise' is not an absolute path"*) ok "an owner/name REPO is named, not silently accepted (a '*/*' test made this arm unreachable)" ;;
  *) bad "bring-up accepted REPO=daniel-ospina/tortoise without a word — the guard is inert for the class it names: $BR_OUT" ;;
esac
printf 'DEEPSEEK_API_KEY=fake\nexport REPO=/srv/cell/checkout\n' > "$T/keys.env"
br ok normal --check
case "$BR_OUT" in
  *"REPO='/srv/cell/checkout' is not an absolute path"*) bad "an ABSOLUTE path REPO was warned about — the guard now fires on the shape it must accept: $BR_OUT" ;;
  *) ok "an absolute-path REPO stays silent (a guard that fires on everything is not a guard)" ;;
esac
printf 'DEEPSEEK_API_KEY=fake\n' > "$T/keys.env"

say_case "a NEW box is born PINNED: a linked worktree plus the sha+timestamp record"
rm -rf "$T/home/harness" "$T/home/.harness-path" "$T/home/.pi/agent/state/HARNESS-PIN"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "bring-up succeeds with no pin present (it materialises one)" \
                   || bad "bring-up failed on a box with no pin (rc=$BR_RC): $BR_OUT"
PIN_SHA="$(git -C "$INFRA" rev-parse origin/main)"
PIN_DIR="$T/home/harness/$(printf '%s' "$PIN_SHA" | cut -c1-12)"
if [ -f "$PIN_DIR/.git" ] && git -C "$PIN_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  ok "the pin is a REAL LINKED WORKTREE ($PIN_DIR) — '.git' is a FILE linking it to the checkout"
else
  bad "no linked worktree at $PIN_DIR — the pin was not materialised (ls: $(ls -A "$T/home/harness" 2>/dev/null | tr '\n' ' '))"
fi
[ -f "$PIN_DIR/scripts/orchestrator-harness/orch-loop.sh" ] \
  && ok "the pinned worktree carries the harness (orch-loop.sh)" \
  || bad "the pinned worktree carries no harness — a controller started from it would exit at once"
[ "$(head -1 "$T/home/.harness-path" 2>/dev/null)" = "$PIN_DIR/scripts/orchestrator-harness" ] \
  && ok ".harness-path names the pinned harness (what cloud-cell-supervisor.sh start reads)" \
  || bad ".harness-path is '$(head -1 "$T/home/.harness-path" 2>/dev/null)' (want $PIN_DIR/scripts/orchestrator-harness)"
REC="$T/home/.pi/agent/state/HARNESS-PIN"
[ "$(head -1 "$REC" 2>/dev/null)" = "$PIN_SHA" ] \
  && ok "HARNESS-PIN line 1 is the FULL sha, so 'status' can read it with head -1" \
  || bad "HARNESS-PIN line 1 is '$(head -1 "$REC" 2>/dev/null)' (want $PIN_SHA)"
case "$(sed -n '2p' "$REC" 2>/dev/null)" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z)
    ok "HARNESS-PIN line 2 is the timestamp (a pin with no age cannot be judged stale)" ;;
  *) bad "HARNESS-PIN carries no ISO timestamp on line 2 — got '$(sed -n '2p' "$REC" 2>/dev/null)'" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) ok "the pinned box reaches CELL READY" ;;
  *) bad "the pinned box never reached CELL READY — output: $BR_OUT" ;;
esac

say_case "an EXISTING pin is recorded as the commit it is ON — never as origin/main by assumption"
# ⛔ REVIEW FINDING (P1) ON THIS PR: the accept-existing arm used to write `$want` (origin/main's sha) into
# HARNESS-PIN while accepting a worktree that was on an OLDER commit — so `status` printed a sha the box
# was not deployed to: the "pin says one thing, deployment is another" false PASS this whole step exists
# to remove. It also picked "whichever child the glob yielded first", so the choice depended on
# lexicographic order. Both are pinned here: the record carries the worktree's OWN HEAD, the divergence
# is said out loud with the verb that advances it, and a `--check` does not silently redeploy.
PIN_OLD="$(git -C "$PIN_DIR" rev-parse HEAD 2>/dev/null)"
printf 'advance\n' > "$INFRA/scripts/orchestrator-harness/marker.txt"
git -C "$INFRA" add -A
git -C "$INFRA" commit -q -m "advance origin/main past the pin"
git -C "$INFRA" push -q origin main
PIN_NEW="$(git -C "$INFRA" rev-parse origin/main)"
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$PIN_OLD" != "$PIN_NEW" ] && ok "fixture: origin/main advanced past the pinned commit (the state under test)" \
  || bad "fixture: origin/main did not advance, so this case proves nothing"
[ "$BR_RC" -eq 0 ] && ok "an existing (behind) pin does not fail the check (a check must not redeploy)" \
                   || bad "the check failed on a box whose pin is merely behind (rc=$BR_RC): $BR_OUT"
[ "$(head -1 "$REC" 2>/dev/null)" = "$PIN_OLD" ] \
  && ok "HARNESS-PIN records the commit the worktree is ACTUALLY on ($(printf '%s' "$PIN_OLD" | cut -c1-12)), not origin/main's" \
  || bad "HARNESS-PIN line 1 is '$(head -1 "$REC" 2>/dev/null | cut -c1-12)' — it claims a commit the pin is not on (want $(printf '%s' "$PIN_OLD" | cut -c1-12))"
case "$BR_OUT" in
  *"is NOT at origin/main"*) ok "the divergence is REPORTED, with the verb that advances it" ;;
  *) bad "the box is behind its pin and nothing said so — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"run 'cloud-cell-supervisor.sh apply'"*|*"cloud-cell-supervisor.sh apply"*) ok "the report names 'apply' (the remedy), not just the gap" ;;
  *) bad "the behind-pin report names no remedy — output: $BR_OUT" ;;
esac
[ "$(head -1 "$T/home/.harness-path" 2>/dev/null)" = "$PIN_DIR/scripts/orchestrator-harness" ] \
  && ok ".harness-path still names the pin the box is ON (unchanged by the behind report)" \
  || bad ".harness-path moved to '$(head -1 "$T/home/.harness-path" 2>/dev/null)' — a check redeployed the box"
# ⛔ The glob-order defect, DETERMINISTICALLY (review P2 on this PR): the first version of this case put
# the older pin at a random sha-named path, so whether "first glob match" picked the wrong child was a
# ~50% coin flip — and with the RECORD bug still present, `$want` was written regardless of which child
# was chosen, so the two defects masked each other and the case could not fail at all. Two changes make
# it a real detector: the older pin is renamed to `000000000000`, which sorts BEFORE any sha, so
# glob-order selection picks it EVERY time; and the record is read back as the OLD commit's sha, so the
# only logic that can produce the right answer is "prefer the child at the ref".
git -C "$INFRA" worktree remove --force "$PIN_DIR" >/dev/null 2>&1 || true
git -C "$INFRA" worktree add -q --detach "$T/home/harness/000000000000" "$PIN_OLD" >/dev/null 2>&1
PIN_REF_DIR="$T/home/harness/$(printf '%s' "$PIN_NEW" | cut -c1-12)"
git -C "$INFRA" worktree add -q --detach "$PIN_REF_DIR" "$PIN_NEW" >/dev/null 2>&1
printf '%s\n' "$TOK_BODY" > "$TOK"
br ok normal --check
[ "$(head -1 "$REC" 2>/dev/null)" = "$PIN_NEW" ] \
  && ok "with a pin at the ref present AND an older pin that sorts first, the child AT THE REF is CHOSEN" \
  || bad "the pin chosen was '$(head -1 "$REC" 2>/dev/null | cut -c1-12)' — selection follows GLOB ORDER (the older 000000000000 pin), not the ref"
[ "$(head -1 "$T/home/.harness-path" 2>/dev/null)" = "$PIN_REF_DIR/scripts/orchestrator-harness" ] \
  && ok "and .harness-path names THAT pin, so the controller starts from it" \
  || bad ".harness-path names '$(head -1 "$T/home/.harness-path" 2>/dev/null)' — the harness path did not follow the selection"

echo
# ── 11) swap: a cell with NO swap must get one — the measured shape (agent-infra#2390) ───────────
# cell-3 at 345M available with 17 lanes and two pytest runs has nowhere to put a spike: the next
# allocation is an OOM kill. The bring-up is the one step that can escalate, so it must provision
# swap, ACTIVATE it, and read it back from the kernel record rather than trust `swapon`'s status.
say_case "swap absent -> provisioned, activated, persisted, swappiness pinned"
# RESET to the measured shape: no swap row, no file, no fstab line (case 2 already ran this path).
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"
: > "$T/fstab"
printf '60\n' > "$T/swappiness"
rm -f "$T/swapfile" "$T/sysctl.d/99-cell-swap.conf"
: > "$SWAP_LOG"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "bring-up exits 0 with swap provisioned (rc=$BR_RC)" \
  || bad "bring-up FAILED provisioning swap (rc=$BR_RC): $BR_OUT"
[ -f "$T/swapfile" ] && ok "the swapfile was created at \$SWAPFILE" \
  || bad "no swapfile was created"
[ "$(grep -c '^fallocate ' "$SWAP_LOG" 2>/dev/null)" = 1 ] \
  && ok "the file was ALLOCATED once (fallocate, not a sparse region of zeros)" \
  || bad "expected exactly 1 fallocate call, got: $(cat "$SWAP_LOG" 2>/dev/null)"
# The MODE, not just the file: a world-readable swapfile leaks the pages of every process on the box,
# and nothing else here would notice `chmod 600` being dropped (the fixture stays private either way).
[ "$(ls -l "$T/swapfile" 2>/dev/null | cut -c1-10)" = "-rw-------" ] \
  && ok "the swapfile is mode 600 (not world-readable)" \
  || bad "the swapfile mode is '$(ls -l "$T/swapfile" 2>/dev/null | cut -c1-10)', expected -rw-------"
# ORDER, not presence: an implementation that swapped on before formatting would still log both.
MK_LINE="$(grep -n '^mkswap ' "$SWAP_LOG" 2>/dev/null | cut -d: -f1)"
SW_LINE="$(grep -n '^swapon ' "$SWAP_LOG" 2>/dev/null | cut -d: -f1)"
[ -n "$MK_LINE" ] && [ -n "$SW_LINE" ] && [ "$MK_LINE" -lt "$SW_LINE" ] \
  && ok "mkswap ran BEFORE swapon (an unformatted file is never activated)" \
  || bad "mkswap/swapon order is wrong or a call is missing: $(cat "$SWAP_LOG" 2>/dev/null)"
grep -qF "$T/swapfile file " "$T/proc-swaps" 2>/dev/null \
  && ok "the kernel swap record carries the new area (the read-back, not swapon's exit status)" \
  || bad "the swap record has no row for the file: $(cat "$T/proc-swaps" 2>/dev/null)"
# 4096 MB = 4194304 KB, the SWAP_MB value pinned above.
grep -qF "$T/swapfile file 4194304 " "$T/proc-swaps" 2>/dev/null \
  && ok "the active area matches the requested size (4096M)" \
  || bad "the active area is not the requested size: $(cat "$T/proc-swaps" 2>/dev/null)"
case "$BR_OUT" in
  *"swap: 4096M active"*) ok "the report states the measured swap total and target" ;;
  *) bad "the swap line does not report the reading: $BR_OUT" ;;
esac
[ "$(grep -cF "$T/swapfile none swap sw" "$T/fstab" 2>/dev/null)" = 1 ] \
  && ok "an fstab entry was added, once (the swap survives a reboot)" \
  || bad "expected exactly one fstab entry, got: $(cat "$T/fstab" 2>/dev/null)"
[ "$(cat "$T/swappiness" 2>/dev/null)" = "30" ] \
  && ok "vm.swappiness was pinned to 30 (not left at the image default of 60)" \
  || bad "vm.swappiness is '$(cat "$T/swappiness" 2>/dev/null)', expected 30"
grep -qxF 'vm.swappiness=30' "$T/sysctl.d/99-cell-swap.conf" 2>/dev/null \
  && ok "the boot-time pin is written to \$SWAP_SYSCTL_CONF" \
  || bad "no boot-time swappiness pin: $(cat "$T/sysctl.d/99-cell-swap.conf" 2>/dev/null)"

# ── 12) IDEMPOTENCY: a second run must not touch a provisioned cell ────────────────────────────
# Rewriting a LIVE swap area is an outage for every page in it, and re-appending the fstab line is
# how a re-run slowly corrupts the boot path. So: no second fallocate/mkswap/swapon, no duplicate
# fstab row, and the report says so.
say_case "swap already provisioned -> nothing is re-created (idempotent)"
: > "$SWAP_LOG"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "a re-run exits 0 (rc=$BR_RC)" || bad "a re-run FAILED (rc=$BR_RC): $BR_OUT"
[ ! -s "$SWAP_LOG" ] && ok "a re-run issued NO fallocate/mkswap/swapon/swapoff (the area was left alone)" \
  || bad "a re-run touched the live area: $(cat "$SWAP_LOG" 2>/dev/null)"
case "$BR_OUT" in
  *"already provisioned"*) ok "the report says the cell was already provisioned" ;;
  *) bad "the re-run does not report the existing swap: $BR_OUT" ;;
esac
[ "$(grep -cF "$T/swapfile none swap sw" "$T/fstab" 2>/dev/null)" = 1 ] \
  && ok "the fstab entry was not duplicated" \
  || bad "the fstab entry was duplicated: $(cat "$T/fstab" 2>/dev/null)"

# ── 12b) ACTIVE but NOT PERSISTED: the fstab line is re-established on the "already provisioned"
# path too. An area a hand `swapon` (or a first run whose append failed) left out of fstab is
# otherwise certified for ever, and the cell comes back from a reboot with NO swap — the measured
# defect, one power cycle later. The check must ADD the entry and still not touch the live area.
say_case "active swap with NO fstab entry -> the entry is added, the area is not touched"
: > "$T/fstab"
: > "$SWAP_LOG"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "the run exits 0 (rc=$BR_RC)" || bad "the run FAILED (rc=$BR_RC): $BR_OUT"
[ "$(grep -cF "$T/swapfile none swap sw" "$T/fstab" 2>/dev/null)" = 1 ] \
  && ok "the missing fstab entry was ADDED on the already-provisioned path" \
  || bad "an active swap area was left unpersisted: $(cat "$T/fstab" 2>/dev/null)"
[ ! -s "$SWAP_LOG" ] && ok "the live area was not swapped off or re-created to persist it" \
  || bad "the live area was touched: $(cat "$SWAP_LOG" 2>/dev/null)"

# ── 12c) a `noauto` ENTRY IS NOT A BOOT MOUNT. It names the file in field 1 but explicitly does not
# mount at boot, so a first-field-only match reports "survives a reboot" for the one entry that
# guarantees it does not.
say_case "an fstab entry with noauto does NOT count as persisted"
printf '%s none swap noauto 0 0\n' "$T/swapfile" > "$T/fstab"
: > "$SWAP_LOG"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "the run exits 0 (rc=$BR_RC)" || bad "the run FAILED (rc=$BR_RC): $BR_OUT"
[ "$(grep -cF "$T/swapfile none swap sw 0 0" "$T/fstab" 2>/dev/null)" = 1 ] \
  && ok "a real boot entry was added beside the noauto one" \
  || bad "the noauto entry was accepted as a boot mount: $(cat "$T/fstab" 2>/dev/null)"
printf '%s none swap sw 0 0\n' "$T/swapfile" > "$T/fstab"   # restore the persisted shape

# ── 12d) A LIVE AREA BELOW TARGET IS NOT RESIZED. `swapoff` faults every swapped page back into RAM,
# and this step runs on a box already short of it — the one action that could OOM-kill the lanes the
# swap exists to protect. It must be REPORTED, not performed: a failed re-allocation after a removal
# is how a cell that had some swap ends up with NONE.
say_case "a live area below target is reported, never swapped off"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"
printf '%s file 1048576 0 -2\n' "$T/swapfile" >> "$T/proc-swaps"   # 1024M live, target 4096M
: > "$SWAP_LOG"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "the run exits 0 (rc=$BR_RC)" || bad "the run FAILED (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"NOT resizing a live area"*) ok "the shortfall is REPORTED as a decision not to resize" ;;
  *) bad "the below-target live area was not reported: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"READING: MemTotal="*) ok "the report carries the reading" ;;
  *) bad "the report does not carry the reading: $BR_OUT" ;;
esac
[ ! -s "$SWAP_LOG" ] && ok "nothing was swapped off, re-allocated or re-formatted" \
  || bad "a live area was destroyed by a --check: $(cat "$SWAP_LOG" 2>/dev/null)"

# ── 12e) THE BOOT-TIME PIN IS VERIFIED ON ITS OWN. When the runtime value already reads 30, a
# pin_swappiness that only writes the drop-in inside the "runtime differs" branch reports "pinned at
# boot" while the file does not exist — and the cell reverts to the image default at the next reboot,
# with the one line an operator greps reading as success.
say_case "runtime already 30 -> the boot-time pin is still written and verified"
printf '30\n' > "$T/swappiness"
rm -f "$T/sysctl.d/99-cell-swap.conf"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
grep -qxF 'vm.swappiness=30' "$T/sysctl.d/99-cell-swap.conf" 2>/dev/null \
  && ok "the drop-in was written although the runtime value already matched" \
  || bad "the boot-time pin was reported on the strength of the runtime value: $(cat "$T/sysctl.d/99-cell-swap.conf" 2>/dev/null)"
case "$BR_OUT" in
  *"runtime and pinned at boot"*) ok "the report distinguishes the runtime value from the boot pin" ;;
  *) bad "the swappiness line does not name both halves: $BR_OUT" ;;
esac

# ── 12f) NOT ENOUGH FREE DISK: a swapfile is not reclaimable by the disk reaper, so allocating one
# on a cell near the threshold trades an OOM kill for a dead cell (worktree/uv fail at ~97%).
say_case "not enough free disk -> refused with the reading, no CELL READY"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"
printf '60\n' > "$T/swappiness"
BR_OUT="$(PATH="$STUB:$PATH" \
          CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
          GH_TOKEN_FILE="$TOK" CURL_STUB_MODE=normal \
          SWAP_AVAIL_KB=1024 \
          REPO_SLUG="daniel-ospina/tortoise" \
          bash "$BRINGUP" --check 2>&1)"
BR_RC=$?
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) when the swapfile would not fit" \
  || bad "bring-up returned 0 and allocated a swapfile on a full disk"
case "$BR_OUT" in
  *"not enough free disk"*"free 1024K"*) ok "the refusal names the free-space reading it acted on" ;;
  *) bad "the refusal does not print the disk reading: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness after refusing to allocate" ;;
  *) ok "never claims CELL READY after the refusal" ;;
esac
# restore the provisioned shape for the cases that follow
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"
printf '%s file 4194300 0 -2\n' "$T/swapfile" >> "$T/proc-swaps"
printf '30\n' > "$T/swappiness"

# ── 13) REFUSAL: a cell that cannot get swap must not be certified ────────────────────────────
# The failure this removes is a box that looks healthy at 345M available and then silently loses
# lanes. The refusal must name the READING (MemTotal, SwapTotal, target) so an operator can act on
# it, and must not print CELL READY over a cell with no swap.
say_case "cannot escalate -> refused WITH the reading, no CELL READY"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"
rm -f "$T/swapfile"
BR_OUT="$(PATH="$STUB:$PATH" \
          CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
          GH_TOKEN_FILE="$TOK" CURL_STUB_MODE=normal \
          SWAP_SUDO=false \
          REPO_SLUG="daniel-ospina/tortoise" \
          bash "$BRINGUP" --check 2>&1)"
BR_RC=$?
[ "$BR_RC" -ne 0 ] && ok "bring-up exits non-zero ($BR_RC) when it cannot create swap" \
  || bad "bring-up returned 0 with NO swap on the cell"
case "$BR_OUT" in
  *"cannot escalate to root"*) ok "the refusal names escalation as the reason" ;;
  *) bad "the refusal does not name why it could not act: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"READING: MemTotal="*"SwapTotal="*"target="*) ok "the refusal PRINTS THE READING (MemTotal/SwapTotal/target)" ;;
  *) bad "the refusal does not print the reading: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness with no swap on the cell (fail-open)" ;;
  *) ok "never claims CELL READY without swap" ;;
esac

# ── 14) the KERNEL'S ROUNDING is not a shortfall (found on a live cell) ──────────────────────
# A 4096M swapfile reports 4194300K = 4095M in /proc/swaps: the kernel rounds the area down to whole
# pages and drops the swap header. Without slack that reads as "below target", so every bring-up
# would WARN on a healthy cell and — worse — swapoff/re-create a LIVE area. Measured on this cell
# (`/swapfile file 4194300 0 -2` for a `-l 4096M` file), pinned here so the rounding cannot come back
# as a re-creation loop.
say_case "a kernel-rounded area (4095M for a 4096M request) is NOT re-created"
printf 'Filename\tType\tSize\tUsed\tPriority\n' > "$T/proc-swaps"
printf '%s file 4194300 0 -2\n' "$T/swapfile" >> "$T/proc-swaps"
: > "$SWAP_LOG"
SWAP_STUB_LOG="$SWAP_LOG" br ok normal --check
[ "$BR_RC" -eq 0 ] && ok "a re-run on the rounded area exits 0 (rc=$BR_RC)" \
  || bad "a rounded area FAILED the run (rc=$BR_RC): $BR_OUT"
case "$BR_OUT" in
  *"already provisioned"*) ok "4095M counts as provisioned against a 4096M target" ;;
  *) bad "the rounded area is not recognised as provisioned: $BR_OUT" ;;
esac
[ ! -s "$SWAP_LOG" ] && ok "nothing was swapped off or re-created (a live area was left alone)" \
  || bad "the rounded area was re-created: $(cat "$SWAP_LOG" 2>/dev/null)"

# ── 15) the SIZING PREDICATE, driven from the shipped function ─────────────────────────────────
# Extracted and driven, not re-derived here: a copy of `max(4 GiB, MemTotal/4)` written into this
# suite would pass against a build whose predicate had been changed to a flat number.
say_case "sizing predicate: max(4 GiB, RAM/4), capped at 16 GiB"
sed -n '/^swap_target_mb() {/,/^}/p' "$BRINGUP" > "$T/target.sh"
if [ -s "$T/target.sh" ]; then
  ( unset SWAP_MB
    . "$T/target.sh"
    t4096=$(swap_target_mb 8011)    # the measured 8 GiB cell: 25% is 2 GiB, below the floor
    tfloor=$(swap_target_mb 2048)   # even a 2 GiB box gets 4 GiB
    t32=$(swap_target_mb 32768)
    t64=$(swap_target_mb 65536)     # capped
    SWAP_MB=512; tover=$(swap_target_mb 32768)
    printf '%s %s %s %s %s' "$t4096" "$tfloor" "$t32" "$t64" "$tover" ) > "$T/target.out"
  got="$(cat "$T/target.out")"
  [ "$got" = "4096 4096 8192 16384 512" ] \
    && ok "8011M->4096M, 2048M->4096M (floor), 32768M->8192M, 65536M->16384M (cap), SWAP_MB=512->512M" \
    || bad "predicate drift: got '$got', expected '4096 4096 8192 16384 512'"
else
  bad "swap_target_mb() is no longer extractable from the shipped script"
fi

# ── 16) the ARMING PREDICATE, driven from the shipped function ────────────────────────────────
# #2164: a cell reported CELL READY while every lane on it logged `#984 … only the string scanner is
# active`. The ready path now conditions its claim on the layer's own activation line, and the
# direction of that condition is the whole point — read backwards it certifies a DISARMED cell as
# armed, which is the defect. Driven from the shipped predicate (extracted, not re-derived), and
# driven in BOTH directions so a predicate that always answers the same way cannot pass.
say_case "arming predicate: a DISARMED activation line is DEGRADED, an armed one is not"
sed -n '/^gh_shim_disarmed() {/,/^}/p' "$BRINGUP" > "$T/shimsed.sh"
if [ -s "$T/shimsed.sh" ]; then
  ( . "$T/shimsed.sh"
    armed='activation: gh shim PRESENT at /home/cell/.pi/agent/gate-bin/gh'
    disarmed='activation: gh shim PRESENT at /home/cell/.pi/agent/gate-bin/gh (DISARMED: AGENT_GH_SHIM=0)'
    absent='activation: (none) gh shim absent — string scanner only'
    gh_shim_disarmed "$armed"    && printf '1' || printf '0'
    gh_shim_disarmed "$disarmed" && printf '1' || printf '0'
    gh_shim_disarmed "$absent"   && printf '1' || printf '0'
  ) > "$T/shim.out"
  got=$(cat "$T/shim.out")
  # armed=0 (the caller's else: NOT degraded), DISARMED=1 (the caller's warn arm), absent=0 — an
  # absent shim is settled by `--verify`'s rc=0 before this predicate is ever consulted.
  [ "$got" = "010" ] \
    && ok "armed->NOT degraded, DISARMED->DEGRADED, no activation line->not this predicate's call" \
    || bad "the arming predicate is INVERTED or blind: got '$got', expected '010' (armed, DISARMED, absent)"
else
  bad "gh_shim_disarmed() is no longer extractable from the shipped script"
fi

echo
say_case "the controller check resolves the installer from the LAYER, not from where this script was pushed"
# ⛔ A REAL CELL RUNS THIS SCRIPT FROM /tmp (pushed standalone). Before the #1938 farm entry the installer
# was in no farm array at all, so a check that only looks "beside this script" (or in
# $HOME/.pi/agent/scripts) DIED on every provisioned cell — killing the bring-up it was added to protect.
# Resolution must use the layer checkout check_operational_layer just installed, which is what this arm
# pins. ⛔ AND THE ARM ALSO PINS THE ORDER, which #1938 made load-bearing: this fixture's HOME and
# CELL_HOME are the SAME directory (the bring-up itself exports HOME="$CELL_HOME"), so once the farm
# delivers the installer, `$HOME/.pi/agent/scripts` resolves on a compliant cell and would win unless
# `$LAYER_ROOT` is tried first — pairing an installer of one vintage with the layer's unit templates.
# ⛔ THE ORDER IS PINNED STATICALLY, ON PURPOSE, AND THE REASON IS MEASURED: a DYNAMIC sentinel cannot
# discriminate here. `install-controller-service.sh` is a `fleet_srcs` member, and the operational-layer
# step farms it to `$HOME/.pi/agent/scripts/` EARLIER IN THIS SAME RUN — on top of any sentinel — so by
# the time the controller check resolves a candidate, both paths hold byte-identical files and the two
# orders are observationally equal. A sentinel arm here would therefore be GREEN under both orders: an
# inert enforcer, which is worse than no arm because it advertises a guarantee it cannot fail on. So the
# assertion below reads the shipped `for cand` list and reddens if those two lines ever swap.
mkdir -p "$T/standalone"
cp "$BRINGUP" "$T/standalone/cloud-cell-bringup.sh"
printf '%s\n' "$TOK_BODY" > "$TOK"
SA_RC=0
SA_OUT="$(PATH="$STUB:$PATH" CELL_HOME="$T/home" WORKDIR="$T/cell" ENV_FILE="$T/keys.env" \
          GH_TOKEN_FILE="$TOK" GH_STUB_MODE=ok CURL_STUB_MODE=normal \
          INFRA_ROOT="$(cd "$HERE/.." && pwd)" REPO_SLUG="daniel-ospina/tortoise" \
          REPO_IDENTITY_ROOTS="$T/ident-empty" \
          bash "$T/standalone/cloud-cell-bringup.sh" --check 2>&1)" || SA_RC=$?
case "$SA_OUT" in
  *"controller supervised"*) ok "a standalone-pushed bring-up finds the installer in the layer checkout" ;;
  *"install-controller-service.sh not found"*) bad "a standalone-pushed bring-up cannot find the installer — every cell bring-up dies at the controller check" ;;
  *) bad "the standalone run did not reach the controller check (rc=$SA_RC): $(printf '%s' "$SA_OUT" | tail -6 | tr '\n' ' ')" ;;
esac
# ⛔ THE ORDER (see the note above): `$LAYER_ROOT/scripts` MUST precede `$HOME/.pi/agent/scripts` in the
# shipped candidate list, because #1938 makes the farmed copy resolve on every compliant cell and it has
# no `../templates`. Static by necessity, not by preference: the farm overwrites the destination with the
# layer's own bytes within this same run, so no dynamic probe can tell the two orders apart.
SA_CANDS="$(awk '/^check_controller_service\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$BRINGUP")"
SA_CANDS="$(printf '%s\n' "$SA_CANDS" | sed -n '/for cand in /,/^  done$/p')"
SA_LAYER_LINE="$(printf '%s\n' "$SA_CANDS" | grep -n 'LAYER_ROOT:-}/scripts/install-controller-service' | head -1 | cut -d: -f1)"
SA_HOME_LINE="$(printf '%s\n' "$SA_CANDS" | grep -n 'HOME:-}/.pi/agent/scripts/install-controller-service' | head -1 | cut -d: -f1)"
if [ -n "$SA_LAYER_LINE" ] && [ -n "$SA_HOME_LINE" ] && [ "$SA_LAYER_LINE" -lt "$SA_HOME_LINE" ]; then
  ok "…and the LAYER candidate precedes the farmed \$HOME candidate, so installer and supervisor share one vintage (#1938 made this order load-bearing)"
else
  bad "the farmed \$HOME candidate precedes the layer candidate (or a candidate is gone) — a stale farmed installer would render the layer's unit templates; measured lines: layer=${SA_LAYER_LINE:-ABSENT} home=${SA_HOME_LINE:-ABSENT}"
fi
rm -rf "$T/standalone"

# ══ REPO IDENTITY (agent-infra#3521) — a directory must not lie about which repo it is ══════════
# MEASURED 2026-11-05 on cell-2: `/home/cmux/agent-infra` was a checkout of `daniel-ospina/tortoise`.
# Nothing errored — `pull/3456/head` would not resolve, its `main` reported commits no other box had,
# and every lane told `cd /home/cmux/agent-infra` did tortoise work, silently. The four other cells
# were clean, so the check did not exist and nothing noticed.
#
# WHAT EACH ARM PINS, and why the assertion is what it is:
#   * the DIRECTION of the comparison — a directory named `tortoise` holding an agent-infra checkout must
#     fail exactly as a directory named `agent-infra` holding tortoise does. A check that matched the
#     name against ANY known slug, or that compared the origin to itself, passes the first arm and fails
#     this one;
#   * that a DECLARED exception is a warn and NOT an exemption from the repo it declares: `harness-src`
#     may hold agent-infra, and `harness-src` holding tortoise is still a directory lying about itself;
#   * that a duplicate repo at two heads is REPORTED with both paths and the tree the cell resolves to
#     (not fatal — several trees can be legitimate — but never silent);
#   * that a clean box passes and says `ok`, so the check cannot be an always-red arm that tells nobody
#     anything;
#   * that an EMPTY population is an `unverified` VERDICT (not a `warn` with a word in it — the verdict is
#     the contract, because it is what keeps the `CELL READY` banner from claiming the check), so it is
#     never a pass.
# ⛔ THE ARMS ASSERT THE IDENTITY VERDICT, not the whole bring-up's exit status. On a host whose
# launchd/schedule layer refuses (this suite's own documented temp-HOME shape) the run dies AFTER this
# check, and an arm keyed on `rc` would then be measuring that environment rather than this predicate.
# A FATAL arm therefore asserts the `CHECK FAILED [repo identity]` line (which is what a refusal by THIS
# check prints) plus a non-zero rc; a warn/clean arm asserts the emitted verdict lines and the ABSENCE
# of that refusal.
say_case "repo identity: a directory named for one repo that IS another is FATAL, and names all three"
mk_checkout "$T/ident-bad/agent-infra" "https://github.com/daniel-ospina/tortoise.git" a1 \
  && ok "fixture: a checkout of daniel-ospina/tortoise placed at …/agent-infra" \
  || bad "fixture: could not create the mislabelled checkout"
BR_IDENT_ROOTS="$T/ident-bad" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) ok "--check REFUSES the mislabelled directory (the defect was silence; a report-only check would not fix it)" ;;
  *) bad "--check did not refuse a checkout of tortoise sitting at …/agent-infra: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
[ "$BR_RC" -ne 0 ] && ok "and the run exits non-zero (rc=$BR_RC)" || bad "a mislabelled checkout exited 0"
case "$BR_OUT" in
  *"is a checkout of daniel-ospina/tortoise"*) ok "the refusal names the origin it actually is" ;;
  *) bad "the refusal does not name the origin: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
case "$BR_OUT" in
  *"its directory is named 'agent-infra'"*) ok "the refusal names the directory whose name lies" ;;
  *) bad "the refusal does not name the lying directory" ;;
esac
case "$BR_OUT" in
  *"belongs at is '"*"tortoise'"*) ok "the refusal names the path the repo should be at" ;;
  *) bad "the refusal does not say where this repo belongs: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
case "$BR_OUT" in
  *"NOTHING IS MOVED OR DELETED BY THIS CHECK"*) ok "it states that it refuses rather than tidying (the measured tree held worktrees whose commits existed nowhere else)" ;;
  *) bad "the refusal does not say that repair is a human decision" ;;
esac
# The tree must still BE there: a check that repaired by moving the checkout would have destroyed the
# only copy of three worktrees' commits on the live box.
[ -d "$T/ident-bad/agent-infra" ] && ok "the mislabelled checkout is still in place (the check refused; it did not tidy)" \
  || bad "the check MOVED or DELETED a checkout — repair is a human decision"
case "$BR_OUT" in
  *"CELL READY"*) bad "the run claimed CELL READY over a mislabelled box" ;;
  *) ok "it never claims CELL READY over a mislabelled box" ;;
esac

say_case "repo identity: the DIRECTION is proved — a tortoise-named dir holding agent-infra fails too"
mk_checkout "$T/ident-rev/tortoise" "https://github.com/daniel-ospina/agent-infra.git" a2 \
  && ok "fixture: a checkout of agent-infra placed at …/tortoise" \
  || bad "fixture: could not create the reversed mislabel"
BR_IDENT_ROOTS="$T/ident-rev" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*"is a checkout of daniel-ospina/agent-infra"*"belongs at is '"*"agent-infra'"*)
    ok "the comparison reads origin and compares the NAME to it, in that direction" ;;
  *) bad "the reversed mislabel was not refused the same way — the comparison may not be origin-vs-name: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac

say_case "repo identity: a DECLARED exception is a warn naming its reason — and covers ONE repo only"
mk_checkout "$T/ident-exc/harness-src" "https://github.com/daniel-ospina/agent-infra.git" a3 \
  && ok "fixture: a per-commit harness tree (agent-infra at …/harness-src)" \
  || bad "fixture: could not create the declared-exception checkout"
BR_IDENT_ROOTS="$T/ident-exc" br ok normal --check
case "$BR_OUT" in
  *"DECLARED exception name 'harness-src'"*"per-commit harness tree"*) ok "…/harness-src is reported as a declared exception, with the reason that makes it legitimate" ;;
  *) bad "a declared exception was not reported as one: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a DECLARED exception was treated as FATAL — the allowlist does not work" ;;
  *) ok "and it is NOT fatal (an exception is not a defect)" ;;
esac
# The same declared NAME carrying a repo the row never covered: the exemption must not become a hole.
mk_checkout "$T/ident-exc-bad/harness-src" "https://github.com/daniel-ospina/tortoise.git" a4 \
  && ok "fixture: …/harness-src holding tortoise (a repo the row does not cover)" \
  || bad "fixture: could not create the out-of-scope exception checkout"
BR_IDENT_ROOTS="$T/ident-exc-bad" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) ok "a declared NAME carrying a repo the row does not cover is STILL fatal (the exemption is repo-scoped, not name-scoped)" ;;
  *) bad "the allowlist exempted the NAME, so any repo may sit there — the check has a permanent hole: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac

say_case "repo identity: two heads of one repo is a warn naming BOTH paths, both heads, and the resolved tree"
mk_checkout "$T/ident-dup/agent-infra" "https://github.com/daniel-ospina/agent-infra.git" b1 \
  && mk_checkout "$T/ident-dup/ai" "https://github.com/daniel-ospina/agent-infra.git" b2 \
  && ok "fixture: two checkouts of agent-infra at different commits (…/agent-infra and …/ai)" \
  || bad "fixture: could not create the two-head fixture"
BR_IDENT_ROOTS="$T/ident-dup" BR_AMBIENT_REPO="$T/ident-dup/agent-infra" br ok normal --check
case "$BR_OUT" in
  *"is checked out at 2 paths at DIFFERENT heads"*) ok "the two heads are reported as such" ;;
  *) bad "two heads of one repo went unreported (silence is the other half of the measured defect): $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
case "$BR_OUT" in
  *"/ident-dup/agent-infra="*"/ident-dup/ai="*) ok "both paths are named, each with its head" ;;
  *) bad "the duplicate report does not list both paths with their heads: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-700)" ;;
esac
case "$BR_OUT" in
  *"REPO->"*) ok "it names which tree the cell RESOLVES to (an operator cannot choose without it)" ;;
  *) bad "the duplicate report does not name the tree REPO resolves to: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "two heads were treated as FATAL — several trees can be legitimate" ;;
  *) ok "and it is NOT fatal" ;;
esac

say_case "repo identity: a generic CELL CHECKOUT name is allowed for the cell's OWN repo, and refused for any other"
# `orchestrator-bringup.sh`'s own discovery list names `$CELL_HOME/clone`, `$CELL_HOME/repo` and
# `$CELL_HOME/cell-*` as places a cell's checkout may live, so refusing those would be an instrument
# false positive that blocks provisioning. The exemption is REPO-SCOPED: the cell's own repo may sit
# there, another repo may not.
mk_checkout "$T/ident-generic/clone" "https://github.com/daniel-ospina/tortoise.git" d1 \
  && ok "fixture: the cell's OWN repo (tortoise — REPO_SLUG in this suite) under the generic name …/clone" \
  || bad "fixture: could not create the generic-name checkout"
BR_IDENT_ROOTS="$T/ident-generic" br ok normal --check
case "$BR_OUT" in
  *"DECLARED exception name 'clone'"*) ok "…/clone holding the cell's own repo is a declared exception, not a failure" ;;
  *) bad "a generic cell-checkout name holding the cell's own repo was not recognised: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a layout this repo's OWN discovery list names was refused — a false block on provisioning" ;;
  *) ok "and it does not refuse the layout this repo itself blesses" ;;
esac
mk_checkout "$T/ident-generic-bad/clone" "https://github.com/daniel-ospina/agent-infra.git" d2 \
  && ok "fixture: a DIFFERENT repo (agent-infra) under the same generic name" \
  || bad "fixture: could not create the out-of-scope generic checkout"
BR_IDENT_ROOTS="$T/ident-generic-bad" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) ok "…/clone holding ANOTHER repo is still refused (the exemption is repo-scoped)" ;;
  *) bad "a generic name exempted ANY repo — that is a permanent hole: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac

say_case "repo identity: a clean box is ok, and an empty population is not a pass"
mk_checkout "$T/ident-clean/agent-infra" "https://github.com/daniel-ospina/agent-infra.git" c1 \
  && ok "fixture: an agent-infra checkout under its own name" \
  || bad "fixture: could not create the clean checkout"
BR_IDENT_ROOTS="$T/ident-clean" br ok normal --check
case "$BR_OUT" in
  *"ok: repo identity: "*"is a checkout of daniel-ospina/agent-infra"*) ok "a checkout whose directory names its repo is reported ok" ;;
  *) bad "a clean checkout is not reported as ok: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a CLEAN box was refused — the check is always-red and tells nobody anything" ;;
  *) ok "a clean box is not refused (non-vacuity)" ;;
esac
# ⛔ TWO FACTS, ONE ARM. (a) The tree this cell WORKS IN is scanned even when it sits outside every root:
# `WORKDIR`/`REPO` are candidates in their own right — `/tmp/cell-t3` is a SIBLING of `/tmp/cell-ai`, not a
# child of any root (docs/ops/disk-consumers.md), so without this the box's own checkout was never
# identity-checked AND the duplicate report printed "neither REPO, WORKDIR nor O resolves to any of these
# checkouts" while `REPO` WAS one of them. `br()` points WORKDIR at the fixture's `$T/cell`, a real
# repository with no origin — so the arm also pins (b): an origin-less `.git` is UNVERIFIED, not a pass.
BR_IDENT_ROOTS="$T/ident-empty" br ok normal --check
case "$BR_OUT" in
  *"repo identity UNVERIFIED:"*"no readable 'origin'"*) ok "the cell's own WORKDIR is scanned even outside every root, and an origin-less .git is UNVERIFIED (not a pass)" ;;
  *) bad "WORKDIR outside the roots was not scanned, or an origin-less .git read as fine: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
# ⛔ THE OS-HOME ROOT IS COMPUTED WHEN THE CHECK RUNS, NOT WHEN THE FILE LOADS (verification finding on
# the first attempt). `$HOME_ORIG` is assigned at the top of `main()`, AFTER every top-level statement in
# this file — so a default expanded at load time read it as EMPTY and the OS-home root was an inert
# slot while its own comment claimed it was walked. The measured incident's directory is one level under
# the OS home, so this is the difference between catching it and not.
# (its own load-only copy: the arms above build theirs later in the file, and sourcing a copy that does
# not exist yet would assert on an undefined function rather than on the roots)
mkdir -p "$T/roots-bringup"
sed 's/^main "\$@"$/:/' "$BRINGUP" > "$T/roots-bringup/cloud-cell-bringup.sh"
# ⛔ `-u REPO_IDENTITY_ROOTS`: this suite EXPORTS that seam globally, and the arm must exercise the
# SHIPPED default — with the override set it would only prove that the override works.
ROOTS_OUT="$(env -u REPO_IDENTITY_ROOTS CELL_HOME=/fixture/cell-home HOME_ORIG=/fixture/os-home \
  REPO_SLUG=daniel-ospina/tortoise \
  bash -c '. "$1"; repo_identity_roots' _ "$T/roots-bringup/cloud-cell-bringup.sh" 2>&1)"
case "$ROOTS_OUT" in
  *"/fixture/os-home"*) ok "the roots include the OS home, computed at CALL time (not at load time, where \$HOME_ORIG does not exist yet)" ;;
  *) bad "the OS-home root is inert — the measured incident's /home/cmux/agent-infra would never be walked: $ROOTS_OUT" ;;
esac

# (c) an EMPTY population is not a pass — driven at the function level, because every `br` run carries a
# WORKDIR that really is a checkout.
EMPTY_OUT="$(bash -c '. "$1"; ( unset REPO WORKDIR O REPO_SLUG OR; repo_identity_scan "$2" ); echo "rc=$?"' _ \
  "$HERE/orchestrator-harness/repo-slug.sh" "$T/ident-empty" 2>&1)"
case "$EMPTY_OUT" in
  *"NO checkout was found"*"rc=0"*) ok "an empty population is reported, never silently passed" ;;
  *) bad "a walk that found no checkout said nothing — an empty population must not read as clean: $EMPTY_OUT" ;;
esac
# ⛔ THE WORD `UNVERIFIED` IS STILL IN THE MESSAGE, AND THE CONTRACT IS STILL NOT THE WORD (two review
# rounds met here). The bring-up once picked the `CELL READY` token by matching that LITERAL, so a line
# saying only "not a pass" left the banner certifying identity as VERIFIED — on the NORMAL first-bring-up
# path, where the population is legitimately empty because `check_repo_identity` runs BEFORE `check_repo`
# clones `$WORKDIR`. That arm stays (an operator reads the message); the arm BELOW pins the real contract:
# the walker's VERDICT, which a reworded message cannot change.
case "$EMPTY_OUT" in
  *"repo identity UNVERIFIED:"*"NO checkout was found"*) ok "…and the line carries the literal UNVERIFIED the banner token watches (else the banner certifies an identity nothing measured)" ;;
  *) bad "the empty-population line does not carry the UNVERIFIED literal, so a reader is not told: $EMPTY_OUT" ;;
esac
# ⛔ AND IT MAY NOT EARN THE BANNER TOKEN EITHER (review finding, P1 of the third round). The token was
# decided by SUBSTRING-MATCHING "UNVERIFIED" out of a warning, and this is the one unverified verdict whose
# text does not carry that word — so a box where the walk found NOTHING licensed `CELL READY — all links
# verified (…, repo identity, …)`. The verdict is now its own token, so a reworded message cannot change
# it and a caller cannot miss it.
# (its own copy BESIDE A CURRENT library: with a stale or absent one the check returns before it can set
# the token, and this arm would then pass without ever exercising the empty-population verdict)
mkdir -p "$T/token-bringup/orchestrator-harness"
sed 's/^main "\$@"$/:/' "$BRINGUP" > "$T/token-bringup/cloud-cell-bringup.sh"
cp "$HERE/orchestrator-harness/repo-slug.sh" "$T/token-bringup/orchestrator-harness/repo-slug.sh"
EMPTY_TOK="$(env -u WORKDIR -u REPO -u O REPO_IDENTITY_ROOTS="$T/ident-empty" REPO_SLUG=daniel-ospina/agent-infra \
  bash -c '. "$1"; check_repo_identity >/dev/null 2>&1; printf "%s" "$REPO_IDENTITY_TOKEN"' _ \
  "$T/token-bringup/cloud-cell-bringup.sh" 2>&1)"
case "$EMPTY_TOK" in
  "repo identity") bad "an EMPTY population earned the 'repo identity' banner token — the certification line lies about a check that measured nothing" ;;
  *UNVERIFIED*|*PARTIAL*) ok "an empty population does not earn the token ($EMPTY_TOK)" ;;
  *) bad "unexpected banner token for an empty population: $EMPTY_TOK" ;;
esac

say_case "repo identity: the box's OWN repo is read from the tree it WORKS IN, not from a default"'
# ⛔ A REVIEW FOUND THIS AND IT WAS A P1. `own` was read from `$REPO` — which the bring-up NEVER SETS — so
# it fell through to `$REPO_SLUG`, whose DEFAULT is `daniel-ospina/tortoise` on every box. On an
# agent-infra cell that blessed a `clone` holding tortoise (another repo, reported as a declared exception
# and never compared) and refused the same name holding the cell's OWN repo. `$WORKDIR` is the tree the
# box works in, and it is read first now.
mk_checkout "$T/ident-own/cell" "https://github.com/daniel-ospina/agent-infra.git" o1 \
  && mk_checkout "$T/ident-own/home/clone" "https://github.com/daniel-ospina/agent-infra.git" o2 \
  && ok "fixture: the cell's WORKDIR is agent-infra, and …/clone holds the SAME repo" \
  || bad "fixture: could not create the own-repo fixture"
# ⛔ `BR_AMBIENT_REPO`, NOT `BR_EXTRA_ENV`: `br()` assigns WORKDIR (and REPO) AFTER the extra-env list, so an
# extra-env override of WORKDIR is silently discarded — the first cut of this arm asserted against a fixture
# that never ran. `REPO` is the second candidate the walker reads, and the property it pins (the tree the box
# WORKS IN, before the declared default) is the same one.
BR_IDENT_ROOTS="$T/ident-own/home" BR_AMBIENT_REPO="$T/ident-own/cell" br ok normal --check
case "$BR_OUT" in
  *"clone"*"DECLARED exception"*|*"DECLARED exception name 'clone'"*) ok "…/clone holding the cell's OWN repo is a declared exception" ;;
  *) bad "the cell's own repo under a generic name was not recognised — the own repo is being read from a default: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "the cell's OWN repo under …/clone was REFUSED (own read from a hardcoded default, not from WORKDIR)" ;;
  *) ok "and it is not refused" ;;
esac
# …and the mirror direction: a DIFFERENT repo under that name is still refused, with the same WORKDIR.
mk_checkout "$T/ident-own-bad/cell" "https://github.com/daniel-ospina/agent-infra.git" o3 \
  && mk_checkout "$T/ident-own-bad/home/clone" "https://github.com/daniel-ospina/tortoise.git" o4 \
  && ok "fixture: WORKDIR is agent-infra, and …/clone holds tortoise" \
  || bad "fixture: could not create the own-repo negative fixture"
BR_IDENT_ROOTS="$T/ident-own-bad/home" BR_AMBIENT_REPO="$T/ident-own-bad/cell" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) ok "a DIFFERENT repo under …/clone is still FATAL — the own repo is the tree the box works in" ;;
  *) bad "a foreign repo under a generic name read clean: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac

# ⛔ AND THE `$WORKDIR` PATH ITSELF, at the function level: `br()` always sets WORKDIR, so the full-run arm
# above cannot reach it. This is the exact P1 — the tree the box WORKS IN, read before the declared default.
mkdir -p "$T/own-bringup/orchestrator-harness"
sed 's/^main "\$@"$/:/' "$BRINGUP" > "$T/own-bringup/cloud-cell-bringup.sh"
cp "$HERE/orchestrator-harness/repo-slug.sh" "$T/own-bringup/orchestrator-harness/repo-slug.sh"
OWN_OUT="$(WORKDIR="$T/ident-own/cell" REPO_SLUG=daniel-ospina/tortoise \
  bash -c '. "$1"; repo_identity_own_repo' _ "$T/own-bringup/cloud-cell-bringup.sh" 2>&1)"
[ "$OWN_OUT" = "agent-infra" ] \
  && ok "the box's own repo is WORKDIR's origin (agent-infra), not the REPO_SLUG default (tortoise)" \
  || bad "own repo read as '$OWN_OUT' with WORKDIR an agent-infra checkout — a hardcoded default is being used"

say_case "repo identity: a preserved harness copy is declared, but the specific rows still own their names"
# ⛔ THE `harness.*` FAMILY MUST NOT CAPTURE THE MORE SPECIFIC ROWS (review finding, P2). It captured
# `harness.not-a-worktree` (the name this repo's own pin repair tells the operator to create, which has its
# own row and reason) and `harness.<x>-legacy-YYYYMMDD` (whose row exists so a quarantine of ANY repo is a
# declared exception — scoped to agent-infra it refused a tortoise quarantine, with the usual rename remedy).
PRES_OUT="$(bash -c '. "$1"; for n in harness.not-a-worktree harness.quarantine-legacy-20260101 harness.preserved-012629; do printf "%s|" "$(repo_identity_declared "$n" | head -1)"; repo_identity_declared "$n" | tail -1 | cut -c1-40; printf "\n"; done' _ "$HERE/orchestrator-harness/repo-slug.sh" 2>&1)"
case "$PRES_OUT" in
  *"agent-infra|a QUARANTINE created by"*) ok "the pin-repair name keeps its own row and reason" ;;
  *) bad "harness.not-a-worktree lost its own row (the preserved-copy glob captured it): $PRES_OUT" ;;
esac
case "$PRES_OUT" in
  *"*|a dated QUARANTINE"*) ok "a dated quarantine under a harness-prefixed name may still hold ANY repo (the repo COLUMN is asserted, not just the reason — a scoping regression must redden this)" ;;
  *) bad "a harness-prefixed dated quarantine was scoped to one repo — a tortoise quarantine would be refused: $PRES_OUT" ;;
esac
case "$PRES_OUT" in
  *"agent-infra|a PRESERVED or STALE harness copy"*) ok "and a preserved copy is declared with its own reason" ;;
  *) bad "harness.preserved-<date> is not declared as a preserved copy: $PRES_OUT" ;;
esac

say_case "repo identity: a real divergence is still REPORTED when another head could not be read"
# ⛔ ORDERING MATTERS (review finding, P2). With the unread arm first, a group of two READABLE heads at
# different commits plus one unborn head said "not a divergence" — a false statement about data the check
# did read. Only the readable heads can establish a divergence; the unread one stays named in the listing.
mk_checkout "$T/ident-divmix/agent-infra" "https://github.com/daniel-ospina/agent-infra.git" dm1 \
  && cp -a "$T/ident-divmix/agent-infra" "$T/ident-divmix/ai" \
  && git -C "$T/ident-divmix/ai" -c user.email=f@x.invalid -c user.name=f commit -q --allow-empty -m dm2 >/dev/null 2>&1 \
  && ok "fixture: two copies of one repo at DIFFERENT commits" \
  || bad "fixture: could not create the diverging pair"
mkdir -p "$T/ident-divmix/harness.preserved-0101"
git init -q "$T/ident-divmix/harness.preserved-0101" >/dev/null 2>&1
git -C "$T/ident-divmix/harness.preserved-0101" remote add origin https://github.com/daniel-ospina/agent-infra.git >/dev/null 2>&1
DIVMIX="$(bash -c '. "$1"; REPO_SLUG=daniel-ospina/agent-infra repo_identity_scan "$2"' _ \
  "$HERE/orchestrator-harness/repo-slug.sh" "$T/ident-divmix" 2>&1)" || true
case "$DIVMIX" in
  *"at DIFFERENT heads"*) ok "two readable heads at different commits are reported as a divergence, even beside an unread one" ;;
  *"could not be READ"*"not a divergence"*) bad "a REAL divergence was reported as 'not a divergence' because another head was unread" ;;
  *) bad "the mixed readable/unread group produced no divergence verdict: $(printf '%s' "$DIVMIX" | tr '\n' ' ' | cut -c1-400)" ;;
esac

say_case "repo identity: two trees whose HEAD cannot be read do not 'agree'"
# ⛔ A REVIEW FOUND THIS AND IT WAS A P2. `_head` holds the sentinel `<unreadable>` for an unborn HEAD
# (`git init` + `remote add`, the exact fixture shape both doctor suites use), so a group of two could not
# be told apart from a group of two that AGREE — and the report printed "all at the same head" about data
# nothing read. The `, `-separator bug inverted: this message invented a convergence.
# Two checkouts with an origin but NO COMMIT: `rev-parse HEAD` answers nothing, which is the shape the
# doctor suite's own `$T/repo` fixture has.
for d in agent-infra ai; do
  mkdir -p "$T/ident-unborn/$d"
  git init -q "$T/ident-unborn/$d" >/dev/null 2>&1
  git -C "$T/ident-unborn/$d" remote add origin https://github.com/daniel-ospina/agent-infra.git >/dev/null 2>&1
done
UNBORN_OUT="$(REPO_SLUG=daniel-ospina/agent-infra \
  bash -c '. "$1"; repo_identity_scan "$2"' _ "$HERE/orchestrator-harness/repo-slug.sh" "$T/ident-unborn" 2>&1)" || true
case "$UNBORN_OUT" in
  *"all at the same head"*) bad "the report claims two trees AGREE on a head it could not read: $(printf '%s' "$UNBORN_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
  *"could not be READ"*|*"unknown"*) ok "an unread HEAD is reported as unknown — neither a divergence nor an agreement" ;;
  *) bad "an unreadable-head group produced no honest line: $(printf '%s' "$UNBORN_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac

say_case "repo identity: a preserved HARNESS copy is not a lying directory, and a group reports only ITS own resolution"
# ⛔ TWO REVIEW FINDINGS, ONE FIXTURE EACH.
# (a) `harness.<suffix>` — `disk-floor.sh` names `harness.stray-*`/`harness.preserved-*` as its stale-copy
#     class and refuses to delete anything carrying `.git`; `docs/ops/disk-consumers.md` MEASURES
#     `harness.preserved-012629` inside `/tmp/cell-home`, a default root. A preserved copy is a real clone of
#     agent-infra, so it read FATAL — a remedy inviting a rename of a preserved copy on a healthy cell.
# (b) the duplicate report's `resolves` scan was not scoped to its group, so the TORTOISE line could report
#     the AGENT-INFRA path as the tree REPO resolves to (and that non-empty value suppressed the honest
#     "nothing here resolves" sentence).
mk_checkout "$T/ident-pinpre/home/harness.preserved-012629" "https://github.com/daniel-ospina/agent-infra.git" pp1 \
  && ok "fixture: a preserved harness copy under the cell home" \
  || bad "fixture: could not create the preserved harness copy"
BR_IDENT_ROOTS="$T/ident-pinpre/home" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a PRESERVED HARNESS COPY was refused — the remedy invites renaming a preserved copy: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
  *"DECLARED exception name 'harness.preserved-012629'"*) ok "a preserved harness copy is a declared exception, not a directory to move" ;;
  *) bad "the preserved harness copy produced no verdict: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-400)" ;;
esac
for r in agent-infra ai tortoise tortoise-old; do
  case "$r" in agent-infra|ai) url=https://github.com/daniel-ospina/agent-infra.git ;; *) url=https://github.com/daniel-ospina/tortoise.git ;; esac
  mk_checkout "$T/ident-two/$r" "$url" "g-$r" || bad "fixture: could not create …/$r"
done
ok "fixture: TWO duplicated repos, so a group can pick up the wrong group's path"
TWO_OUT="$(REPO="$T/ident-two/agent-infra" REPO_SLUG=daniel-ospina/agent-infra \
  bash -c '. "$1"; repo_identity_scan "$2"' _ "$HERE/orchestrator-harness/repo-slug.sh" "$T/ident-two" 2>&1)" || true
# the tortoise group's line must NOT claim REPO (an agent-infra path) as its resolution
TORTOISE_LINE="$(printf '%s\n' "$TWO_OUT" | grep -F 'daniel-ospina/tortoise is checked out')"
case "$TORTOISE_LINE" in
  *"REPO->"*) bad "the tortoise group reported the AGENT-INFRA path as its resolution — a false attribution: $TORTOISE_LINE" ;;
  *) ok "each duplicate group reports only its own resolution" ;;
esac
case "$TORTOISE_LINE" in
  *"neither REPO"*|*"no REPO, WORKDIR or O"*) ok "…and the honest 'nothing here resolves' sentence is not suppressed" ;;
  *) bad "the tortoise group named no resolution at all (the honest sentence was suppressed): $TORTOISE_LINE" ;;
esac

say_case "repo identity: a SUFFIXED working copy is not lying, whatever the separator"
# ⛔ A REVIEW FOUND THIS AND IT WAS A P2. The exemption was dash-only, so `tortoise.old`, `tortoise_wip` and
# `tortoise2` — each naming the repo it holds — were refused FATAL with a remedy inviting a rename.
for suffix in '.old' '_wip' '2'; do
  d="$T/ident-suffix$suffix/home/tortoise$suffix"
  mk_checkout "$d" "https://github.com/daniel-ospina/tortoise.git" "sf$suffix" \
    && ok "fixture: …/tortoise$suffix holding tortoise" \
    || bad "fixture: could not create the …/tortoise$suffix fixture"
  BR_IDENT_ROOTS="$T/ident-suffix$suffix/home" br ok normal --check
  case "$BR_OUT" in
    *"CHECK FAILED [repo identity]"*) bad "…/tortoise$suffix holding tortoise was refused — the separator family is not covered" ;;
    *) ok "…/tortoise$suffix holding tortoise is not refused" ;;
  esac
done

say_case "repo identity: a LEGACY FLAT HARNESS PIN is a declared exception, never a directory to move"
# ⛔ A REVIEW FOUND THIS AND IT WAS A P1. `HARNESS_PIN_DIR` defaults to `$CELL_HOME/harness` and
# `check_harness_pin` supports a LEGACY FLAT PIN where that directory is ITSELF a linked worktree of the
# harness repo. A worktree carries `.git` as a FILE, so the walker SEES it — and without a declared row
# the shipped check emitted a FATAL saying the DEPLOYED HARNESS PIN is a directory lying about itself,
# with a remedy inviting exactly the rename/quarantine this check must never invite, on a healthy cell.
mk_checkout "$T/ident-pin/repo" "https://github.com/daniel-ospina/agent-infra.git" p1 \
  && ok "fixture: an agent-infra checkout to pin FROM" \
  || bad "fixture: could not create the pin source checkout"
git -C "$T/ident-pin/repo" worktree add --detach "$T/ident-pin/home/harness" HEAD >/dev/null 2>&1 \
  && ok "fixture: a LEGACY FLAT PIN — the pin root itself is a linked worktree (…/harness)" \
  || bad "fixture: could not create the flat-pin worktree"
BR_IDENT_ROOTS="$T/ident-pin/home" br ok normal --check
case "$BR_OUT" in
  *"DECLARED exception name 'harness'"*"PIN ROOT"*) ok "the flat pin is reported as a declared exception, with the reason" ;;
  *) bad "a legacy flat harness pin was not recognised: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a HEALTHY cell's deployed harness pin was refused as a lying directory — and the remedy invites moving it" ;;
  *) ok "and it is not fatal (the deployed harness pin is never a directory to move)" ;;
esac
[ -e "$T/ident-pin/home/harness/.git" ] && ok "the pin worktree is still in place (nothing was moved)" \
  || bad "the check removed or moved the harness pin"

say_case "repo identity: a DEPTH-1 LINKED WORKTREE (\$CELL_HOME/wt-<slug>) is NAMED, never refused"
# ⛔ A REVIEW FOUND THIS AND IT WAS A **P0** — a false block on every healthy busy cell. The population
# line says one level is deliberate because "a WORKTREE's directory is named after a BRANCH, not after a
# repo" — but it only excluded the `.worktrees/` SUBdirectory. The fleet's OWN recipe is a worktree at
# DEPTH 1 under the cell home: `git worktree add $HOME/wt-<slug> -b <branch>` (scripts/lane-actions.py),
# measured as 8 trees under `/tmp/cell-home/wt-*` — and `$CELL_HOME` IS `/tmp/cell-home`. Each was
# reported FATAL, so `cloud-cell-doctor` recorded a red on every pass of a healthy cell and
# `cloud-cell-bringup --check` refused one, with a remedy inviting the rename of a LIVE LANE's worktree.
# The discriminator is the `.git` TYPE (.git as a FILE = a worktree/submodule, whose name is a branch),
# never the name — the `wt-<slug>` / `<repo>-wip` family is unbounded, so no table row can close it.
mk_checkout "$T/ident-wt/repo" "https://github.com/daniel-ospina/tortoise.git" w1 \
  && ok "fixture: the cell's OWN repo (tortoise) at the generic name 'repo' — `br` pins REPO_SLUG to tortoise" \
  || bad "fixture: could not create the lane source checkout"
# The worktree MUST branch from the cell's own repo, because that is the healthy state being tested: a
# lane worktree of THIS repo at depth 1. A worktree of a DIFFERENT repo would be a lying directory in its
# own right, which is a different arm (below).
git -C "$T/ident-wt/repo" worktree add --detach "$T/ident-wt/home/wt-1735-identity" HEAD >/dev/null 2>&1 \
  && ok "fixture: a lane worktree at DEPTH 1 under the cell home (.git is a FILE)" \
  || bad "fixture: could not create the depth-1 lane worktree"
BR_IDENT_ROOTS="$T/ident-wt/home" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a HEALTHY cell's live lane worktree was refused as a lying directory — and the remedy invites moving it" ;;
  *) ok "a live lane worktree is not fatal (its name is a branch, not a claim about its repo)" ;;
esac
case "$BR_OUT" in
  *"LINKED WORKTREE"*) ok "…and it is NAMED as a linked worktree, never silent" ;;
  *) bad "the lane worktree was passed over in silence: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
[ -e "$T/ident-wt/home/wt-1735-identity/.git" ] && ok "the lane worktree is still in place (nothing was moved)" \
  || bad "the check removed or moved a live lane's worktree"
# ⛔ AND THE MEASURED DEFECT IS NOT REOPENED BY THIS: cell-2's `/home/cmux/agent-infra` was a real
# CLONE (`.git` a DIRECTORY) holding a DIFFERENT repo. If the `.git`-file exemption ever widened to `.git`
# generally, or the walker stopped comparing real checkouts, this is the arm that would catch it.
# `agent-infra` needs NO table row — it matches the repo the origin names — so this arm exercises the
# plain comparison and its FATAL, not a declared row (review finding, P2: the earlier note here claimed a
# row existed, which would have taught the next lane to edit the table for a name that needs nothing).
mk_checkout "$T/ident-wt/home/agent-infra" "https://github.com/daniel-ospina/tortoise.git" w4 \
  && ok "fixture: a REAL CLONE (.git is a DIRECTORY) named agent-infra, holding tortoise" \
  || bad "fixture: could not create the lying clone"
BR_IDENT_ROOTS="$T/ident-wt/home" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) ok "…while a REAL CLONE that lies about its repo is STILL refused (the cell-2 defect)" ;;
  *) bad "the .git-is-a-file exemption widened to real checkouts — a lying CLONE now reads clean: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
[ "$BR_RC" -ne 0 ] && ok "…and that refusal exits non-zero (rc=$BR_RC)" || bad "a lying real clone exited 0"

say_case "the CELL READY headline cannot contradict the identity token in the same parenthesis"
# ⛔ A REVIEW FOUND THIS AND IT WAS A P2. The line read `CELL READY — all links verified (one home, repo
# identity NOT verified (see the UNVERIFIED lines above), …)`: the token was honest, but the sentence an
# operator and every log-scraper reads FIRST still asserted all links were verified — the exact framing
# the token exists to remove. Source-text tripwire against re-hardcoding the headline.
if grep -qF 'CELL READY — all links verified (one home' "$BRINGUP"; then
  bad "the CELL READY headline is hard-coded to 'all links verified', so it contradicts an UNVERIFIED token in the same line"
else
  ok "the CELL READY headline is derived from what was measured, not hard-coded"
fi

say_case "repo identity: a <repo>-wt WORKING COPY names the repo it holds, so it is not a lie"
# ⛔ A REVIEW FOUND THIS AND IT WAS A **P0** — a second false block on a healthy cell, the CLONED half of
# the same family round 1 closed only for worktrees. MEASURED on the live cell home: `/tmp/cell-home/dmeer-wt`
# is a REAL CLONE (`.git` a DIRECTORY) of `daniel-ospina/DMeer`, and `docs/ops/fleet-liveness.md` records
# `git worktree add ~/tortoise-wip fix/x`. The comparison must be against the repo the ORIGIN names (a box
# legitimately holds OTHER repos), never against the box's own — otherwise every foreign repo under the
# cell home is "a directory lying about itself".
mk_checkout "$T/ident-wtsuf/home/tortoise-wt" "https://github.com/daniel-ospina/tortoise.git" x1 \
  && ok "fixture: a <repo>-wt REAL clone of the cell's own repo" \
  || bad "fixture: could not create the <repo>-wt working copy"
BR_IDENT_ROOTS="$T/ident-wtsuf/home" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a HEALTHY <repo>-wt working copy was refused as a lying directory" ;;
  *) ok "a <repo>-wt working copy is not fatal" ;;
esac
case "$BR_OUT" in
  *"WORKING COPY of daniel-ospina/tortoise"*) ok "…and it is NAMED as a working copy, so the exception stays visible" ;;
  *) bad "the <repo>-wt working copy was passed over in silence: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
# ⛔ IT IS STILL NOT A HOLE: the prefix must be the repo the ORIGIN names. A `<repo>-wt` holding a
# DIFFERENT repo is refused exactly like any other lying name.
mk_checkout "$T/ident-wtsufbad/home/tortoise-wt" "https://github.com/daniel-ospina/agent-infra.git" x2 \
  && ok "fixture: a tortoise-wt clone that actually holds agent-infra" \
  || bad "fixture: could not create the lying <repo>-wt"
BR_IDENT_ROOTS="$T/ident-wtsufbad/home" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) ok "…while a <repo>-wt holding a DIFFERENT repo is still refused" ;;
  *) bad "the <repo>-suffix exemption widened to any repo — a lying working copy now reads clean: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
[ "$BR_RC" -ne 0 ] && ok "…and that refusal exits non-zero (rc=$BR_RC)" || bad "a lying <repo>-wt working copy exited 0"

say_case "repo identity: a LINKED WORKTREE is NAMED and does not fake a verification answer"
# ⛔ TWO REVIEWS MET HERE, AND THE SECOND REVERSED THE FIRST. The worktree's name is a BRANCH, so there is
# nothing the check failed to measure for it — and the fleet's own launcher leaves ~8 such trees on a busy
# cell (`git worktree add $HOME/wt-<slug>`, `$CELL_HOME` = `/tmp/cell-home`). Carrying it as "unverified"
# made every busy cell's doctor abstain forever, so it answers `ok` and is still NAMED (never silent), and
# the duplicate report still lists its path and head. STATED RESIDUAL: a worktree spelled after ANOTHER
# repo therefore reads clean — distinguishing that from a lane worktree needs the branch shape, which is
# unbounded, while treating every worktree as fatal was a measured P0 (a healthy cell refused).
mk_checkout "$T/ident-wtunv/r" "https://github.com/daniel-ospina/tortoise.git" y1 \
  && ok "fixture: the cell's own repo to branch from" \
  || bad "fixture: could not create the worktree source"
git -C "$T/ident-wtunv/r" worktree add --detach "$T/ident-wtunv/home/agent-infra" HEAD >/dev/null 2>&1 \
  && ok "fixture: a worktree of tortoise at a path NAMED agent-infra" \
  || bad "fixture: could not create the mis-named worktree"
BR_IDENT_ROOTS="$T/ident-wtunv/home" br ok normal --check
case "$BR_OUT" in
  *"LINKED WORKTREE"*) ok "…the worktree is NAMED (never silent), with the reason its name is not a claim" ;;
  *) bad "the LINKED WORKTREE was not named at all: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*) bad "a lane worktree was refused — every busy cell would fail provisioning" ;;
  *) ok "…and it is not refused (a healthy cell holds these by design)" ;;
esac

say_case "repo identity: an UNPARSEABLE own-repo declaration is UNVERIFIED, never a wildcard and never a refusal"
# ⛔ A REVIEW FOUND THIS AND IT WAS A P2, in BOTH directions. `repo_identity_own_repo` fell back to raw
# `$REPO_SLUG`/`$OR` with no `repo_slug_valid`, and that value is handed to the generic-name row as the
# EXPECTED repo — where the literal `*` is the documented ANY-REPO exemption.
#   REPO_SLUG='*'                        → `clone` holding `someone/evil` read clean (the exact fail-open
#                                          the generic row's own comment says is not taken);
#   REPO_SLUG='…/tortoise/' (trailing /) → own became 'tortoise/', so a HEALTHY clone of tortoise read
#                                          FATAL — a false block with a remedy to move a tree that is not lying.
# An unparseable declaration means "this box declares no repo of its own", which is already handled
# honestly as `?`/UNVERIFIED.
mk_checkout "$T/ident-ownstar/home/clone" "https://github.com/someone/evil.git" z1 \
  && ok "fixture: a FOREIGN repo under a generic cell-checkout name" \
  || bad "fixture: could not create the foreign repo"
STAR_OUT="$(bash -c '. "$1"; ( unset REPO WORKDIR O OR; REPO_SLUG="*" repo_identity_scan "$2" ); echo "rc=$?"' _ \
  "$HERE/orchestrator-harness/repo-slug.sh" "$T/ident-ownstar/home" 2>&1)"
case "$STAR_OUT" in
  *"allowed only for THE CELL'S OWN repo (*)"*) bad "REPO_SLUG='*' was taken as the ANY-REPO exemption — every repo under a generic name now reads clean" ;;
  *) ok "REPO_SLUG='*' is not a wildcard exemption" ;;
esac
case "$STAR_OUT" in
  *"UNVERIFIED"*) ok "…it falls back to the honest UNVERIFIED path instead" ;;
  *) bad "an unparseable own-repo declaration produced no UNVERIFIED line: $STAR_OUT" ;;
esac
mk_checkout "$T/ident-ownslash/home/clone" "https://github.com/daniel-ospina/tortoise.git" z2 \
  && ok "fixture: a clone of the box's OWN repo under a generic name" \
  || bad "fixture: could not create the own-repo clone"
SLASH_OUT="$(bash -c '. "$1"; ( unset REPO WORKDIR O OR; REPO_SLUG="daniel-ospina/tortoise/" repo_identity_scan "$2" ); echo "rc=$?"' _ \
  "$HERE/orchestrator-harness/repo-slug.sh" "$T/ident-ownslash/home" 2>&1)"
case "$SLASH_OUT" in
  *"CHECK FAILED"*|*"fatal"*) bad "a trailing slash in REPO_SLUG turned a HEALTHY clone of the box's own repo into a lying directory" ;;
  *) ok "a trailing slash in the declaration does not refuse a healthy cell" ;;
esac

say_case "repo identity: two checkouts at the SAME head is reported as same-head, not as a divergence"
# ⛔ A REVIEW FOUND THIS AND IT WAS A FALSE ALARM. The head list was built with ", " and then split on
# `,`, so every value after the first kept a leading space: two copies at the IDENTICAL commit printed
# "DIFFERENT heads (…=abc, …=abc)" and the same-head arm was dead code. The message an operator uses to
# pick a canonical tree must not invent a divergence.
mk_checkout "$T/ident-same/agent-infra" "https://github.com/daniel-ospina/agent-infra.git" s1 \
  && cp -a "$T/ident-same/agent-infra" "$T/ident-same/ai" \
  && ok "fixture: two copies of one repo at the same commit" \
  || bad "fixture: could not create the same-head copies"
BR_IDENT_ROOTS="$T/ident-same" br ok normal --check
case "$BR_OUT" in
  *"all at the same head"*) ok "the same head is reported as same-head" ;;
  *) bad "two copies at the same commit were reported as a divergence: $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-500)" ;;
esac
case "$BR_OUT" in
  *"DIFFERENT heads"*) bad "a divergence was invented where the heads are identical" ;;
  *) ok "and no divergence is invented" ;;
esac

say_case "repo identity: a LYING ALIAS is caught even when the honest spelling sorts first"
# ⛔ A REVIEW FOUND THIS AND IT WAS A P1, reachable by the repair this very check recommends: a symlink
# created to "fix" a mislabelled directory. The walker deduped on the RESOLVED path, so whichever spelling
# sorted first decided the verdict — `tortoise/` (honest) plus `zz-agent-infra -> tortoise/` printed ONE
# ok line and exited 0, while `cd $HOME/zz-agent-infra` did tortoise work with nothing reported. The name
# a lane types is the name that must be compared, so the dedupe key includes the SPELLED name.
mk_checkout "$T/ident-alias/tortoise" "https://github.com/daniel-ospina/tortoise.git" al1 \
  && ln -sfn "$T/ident-alias/tortoise" "$T/ident-alias/zz-agent-infra" \
  && ok "fixture: an honest checkout plus a LYING ALIAS that sorts AFTER it" \
  || bad "fixture: could not create the alias fixture"
BR_IDENT_ROOTS="$T/ident-alias" br ok normal --check
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*"directory is named 'zz-agent-infra'"*) ok "the alias whose name lies is FATAL, by its spelled name" ;;
  *) bad "a lying alias was never name-checked (the dedupe swallowed it): $(printf '%s' "$BR_OUT" | tr '\n' ' ' | cut -c1-600)" ;;
esac
case "$BR_OUT" in
  *"CHECK FAILED [repo identity]"*"'$T/ident-alias/tortoise'"*"named 'zz-agent-infra'"*)
    bad "the FATAL named the HONEST directory as the liar (a remedy that moves it to where it already is)" ;;
  *) ok "and the FATAL does not accuse the honest directory" ;;
esac

say_case "repo identity: a repo-slug.sh from the LAST release cannot brick --check, and it is NAMED"
# ⛔ THE REAL CELL STATE THIS PINS. `$O/repo-slug.sh` is whatever the last release deployed — verified: the
# base commit's copy has no `repo_identity_scan` at all — and the standalone bring-up path (a script
# pushed to /tmp) can only resolve THAT one. Sourcing it succeeds while the walker does not exist, so the
# call returns rc=127 into the fail-closed branch and `--check` REFUSES A HEALTHY BOX — with the repair
# sitting BEHIND the gate that refused (the #8175 stale-flag shape). The check must instead skip a
# candidate without the walker and say UNVERIFIED, naming the stale copy.
LIBBR="$T/bringup-lib.sh"
# ⛔ THE COPY LIVES BESIDE A STALE `orchestrator-harness/repo-slug.sh`, as on a box whose CHECKOUT is
# the one thing that is current for nothing: `BRINGUP_HERE` is resolved from the script's own directory,
# so the fixture must reproduce that layout or the loader arm would assert on a candidate list it never
# built (measured: the first cut of this arm read `lib=[] stale=[]` for that reason).
mkdir -p "$T/stale-bringup/orchestrator-harness" "$T/stale-lib" "$T/empty-home"
sed 's/^main "\$@"$/:/' "$BRINGUP" > "$T/stale-bringup/cloud-cell-bringup.sh"
LIBBR="$T/stale-bringup/cloud-cell-bringup.sh"
grep -q '^main "\$@"$' "$LIBBR" && bad "fixture: main is still live in $LIBBR — the arms below would run a bring-up"
# The previous release's shape, taken from THIS file: everything before the identity section.
awk '/^# ══ REPO IDENTITY/{exit} {print}' "$HERE/orchestrator-harness/repo-slug.sh" > "$T/stale-lib/repo-slug.sh"
cp "$T/stale-lib/repo-slug.sh" "$T/stale-bringup/orchestrator-harness/repo-slug.sh"
if ! grep -q 'repo_slug_from_remote()' "$T/stale-lib/repo-slug.sh" || grep -q 'repo_identity_scan' "$T/stale-lib/repo-slug.sh"; then
  bad "fixture: $T/stale-lib/repo-slug.sh is not the PREVIOUS-RELEASE shape (it must have the parser and no walker)"
else
  ok "fixture: a repo-slug.sh with the parser and NO walker (the last release's copy)"
fi
# (a) the loader must not choose a candidate that cannot answer
LOADED="$(CELL_HOME="$T/empty-home" bash -c '. "$1"; printf "lib=[%s] stale=[%s]\n" "$REPO_SLUG_LIB" "$REPO_SLUG_LIB_STALE"' _ "$LIBBR" 2>&1)"
case "$LOADED" in
  *"lib=[] stale=["*"repo-slug.sh]"*) ok "a candidate with no walker is never the one the check calls ($LOADED)" ;;
  *) bad "the loader accepted a lib that cannot answer — this is the rc=127 path: $LOADED" ;;
esac
# (b) the check itself must WARN and continue, naming the stale copy
STALE_OUT="$(CELL_HOME="$T/empty-home" REPO_IDENTITY_ROOTS="$T/ident-bad" \
  bash -c '. "$1"; REPO_SLUG_LIB=""; REPO_SLUG_LIB_STALE="'"$T/stale-lib/repo-slug.sh"'"; check_repo_identity; echo "rc=$?"' _ "$LIBBR" 2>&1)"; STALE_RC=$?
case "$STALE_OUT" in
  *"predates this check"*) ok "the run NAMES the stale copy instead of pretending it measured anything" ;;
  *) bad "a stale repo-slug.sh was not named: $STALE_OUT" ;;
esac
case "$STALE_OUT" in
  *"rc=0"*) ok "and it does not refuse the box (the UNVERIFIED path is a warning, not a block)" ;;
  *) bad "a stale library REFUSED a healthy box — the repair sits behind the gate that refused: $STALE_OUT" ;;
esac
case "$STALE_OUT" in
  *"FATAL"*) bad "a stale library produced a FATAL over a box nothing was measured on: $STALE_OUT" ;;
  *) ok "no FATAL is raised over a box nothing was measured on" ;;
esac
# (d) ⛔ THE BANNER MAY NOT CLAIM WHAT WAS NOT MEASURED (review finding, P1). `CELL READY — all links
# verified (…, repo identity, …)` is printed on the UNVERIFIED path too (a standalone bring-up whose `$O`
# predates the walker), so the token has to say what this run actually measured. The arm reads the token
# the banner interpolates, because on this host the run does not reach the banner itself (the schedule
# layer refuses a temp HOME first — see the suite header).
STALE_TOK="$(CELL_HOME="$T/empty-home" REPO_SLUG=daniel-ospina/tortoise \
  bash -c '. "$1"; REPO_SLUG_LIB=""; REPO_SLUG_LIB_STALE="'"$T/stale-lib/repo-slug.sh"'"; check_repo_identity >/dev/null 2>&1; printf "%s" "$REPO_IDENTITY_TOKEN"' _ "$LIBBR" 2>&1)"
case "$STALE_TOK" in
  *UNVERIFIED*|*"NOT verified"*) ok "an UNVERIFIED identity keeps the banner from claiming it ($STALE_TOK)" ;;
  *"PARTIALLY"*) ok "an UNVERIFIED identity keeps the banner from claiming it fully ($STALE_TOK)" ;;
  "repo identity") bad "the banner token claims a verified identity on the UNVERIFIED path — a false PASS on the certification line" ;;
  *) bad "the banner token is not tied to what was measured: $STALE_TOK" ;;
esac
# …and the positive control needs a copy whose SIBLING library is CURRENT (`$LIBBR` lives beside the
# STALE one — the fixture for the arms above), so the loader has something that can answer.
mkdir -p "$T/clean-bringup/orchestrator-harness"
sed 's/^main "\$@"$/:/' "$BRINGUP" > "$T/clean-bringup/cloud-cell-bringup.sh"
cp "$HERE/orchestrator-harness/repo-slug.sh" "$T/clean-bringup/orchestrator-harness/repo-slug.sh"
CLEAN_TOK="$(REPO_IDENTITY_ROOTS="$T/ident-clean" REPO_SLUG=daniel-ospina/agent-infra \
  bash -c '. "$1"; check_repo_identity >/dev/null 2>&1; printf "%s" "$REPO_IDENTITY_TOKEN"' _ "$T/clean-bringup/cloud-cell-bringup.sh" 2>&1)"
case "$CLEAN_TOK" in
  "repo identity") ok "and a measured box DOES earn the token (non-vacuity: it is not always the pessimistic string)" ;;
  *) bad "a verified identity did not earn the banner token: $CLEAN_TOK" ;;
esac

# (c) and with NO copy at all, the UNVERIFIED line names what was looked for
MISS_OUT="$(CELL_HOME="$T/empty-home" bash -c '. "$1"; REPO_SLUG_LIB=""; REPO_SLUG_LIB_STALE=""; check_repo_identity; echo "rc=$?"' _ "$LIBBR" 2>&1)"
case "$MISS_OUT" in
  *"was not found"*"rc=0"*) ok "with no copy at all it reports UNVERIFIED and continues (a bare VM is a documented path)" ;;
  *) bad "an absent repo-slug.sh did not report UNVERIFIED, or refused the box: $MISS_OUT" ;;
esac

# ── the DECISION GATE's credential (agent-infra#2642) ────────────────────────────────────────────
# MEASURED 2026-10-24 on agent-infra cell-1: nine owner questions were posted, `ask-owner.py` returned
# exit 2 for every one (no `~/.pi/agent/jev-config.json` on ANY cell), and NOTHING reached the
# `owner-decision` queue the owner reads. The gate was honest and the failure was silent, so the fix
# is a bring-up that either PROVISIONS the credential or REFUSES the box by name.
# These arms pin the three ways that can go wrong: a box certified with no credential at all, a
# credential left in the operator's shell instead of the file a lane reads, and a repair that
# overwrites a store holding a different key (a rotation is a decision, not a repair).
JEVCFG="$T/home/.pi/agent/jev-config.json"
# ⛔ ITS OWN KEYS FILE, NOT `$T/keys.env`: earlier arms REWRITE that fixture (several drop everything
# but DEEPSEEK_API_KEY), so an arm that depended on it would be testing whatever the previous case
# left behind — the order-dependence this suite keeps getting bitten by.
JEVKEYS="$T/keys-withjev.env"
printf 'DEEPSEEK_API_KEY=fake\nTYPESAFE_API_KEY=fake-jev-key\n' > "$JEVKEYS"

say_case "the decision gate: a box with NO TypeSafe credential is REFUSED by name (#2642)"
rm -f "$JEVCFG"
printf 'DEEPSEEK_API_KEY=fake\n' > "$T/keys-nojev.env"      # no decision-gate key anywhere
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-nojev.env" br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "bring-up REFUSES a box whose owner-question gate cannot fire (rc=$BR_RC)" \
                   || bad "bring-up certified a cell that cannot gate a single question — every question it posts is UNSCORED and never queued"
case "$BR_OUT" in
  *"decision gate"*) ok "…and the refusal NAMES the decision gate (not 'provider failed', which sends an operator to the wrong key)" ;;
  *) bad "the refusal does not name the decision gate: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"TYPESAFE_API_KEY"*) ok "…and prescribes the exact fix (the variable to put in keys.env)" ;;
  *) bad "the refusal does not say what to push: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness on a box that cannot reach the owner queue" ;;
  *) ok "does not claim CELL READY with no decision-gate credential" ;;
esac
[ ! -e "$JEVCFG" ] && ok "…and wrote NO store (a refusal must not mint a credential it does not have)" \
                   || bad "a jev store appeared with no key to build it from — something guessed"

say_case "the decision gate: the store is MATERIALISED from the box's own keys.env, mode 600"
rm -f "$JEVCFG"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$JEVKEYS" br ok normal --check    # this box's keys.env carries TYPESAFE_API_KEY
[ "$BR_RC" -eq 0 ] && ok "a box whose keys.env carries the key reaches CELL READY (non-vacuity)" \
                   || bad "a properly provisioned box was refused (rc=$BR_RC): $BR_OUT"
[ "$(jq -r '.apiKey // ""' "$JEVCFG" 2>/dev/null)" = "fake-jev-key" ] \
  && ok "…the store exists and holds the key keys.env delivered" \
  || bad "no store at $JEVCFG, or it holds the wrong key: $(cat "$JEVCFG" 2>/dev/null)"
# ⛔ `ls -l`'s MODE STRING, not `stat`: the portability gate correctly refuses a bare GNU `stat -c`
# (there is no box_* helper for MODE — only for mtime), and this suite runs on macOS as well.
[ "$(ls -ld "$JEVCFG" 2>/dev/null | cut -c1-10)" = "-rw-------" ] \
  && ok "…mode 600 (a credential on disk, not a world-readable one)" \
  || bad "the store's mode is not 600: $(ls -ld "$JEVCFG" 2>/dev/null | cut -c1-10)"
case "$BR_OUT" in
  *"REPAIRED decision gate"*) ok "…and the repair is REPORTED (a silent write is a credential nobody knows exists)" ;;
  *) bad "the materialisation was silent: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"jev: configured"*) ok "…and the configured state is reported as its own line" ;;
  *) bad "the bring-up never reports the decision gate as configured: $BR_OUT" ;;
esac

say_case "the decision gate: an EXISTING store is never overwritten, and a rotation is NAMED"
printf '{"apiKey":"sk_stale_in_store","model":"jev-stored"}\n' > "$JEVCFG"
chmod 600 "$JEVCFG"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$JEVKEYS" br ok normal --check    # keys.env delivers a DIFFERENT key
[ "$(jq -r '.apiKey // ""' "$JEVCFG" 2>/dev/null)" = "sk_stale_in_store" ] \
  && ok "an existing stored key is NOT overwritten by the delivered one (a decision, not a repair)" \
  || bad "the repair overwrote an existing decision-gate credential"
[ "$(jq -r '.model // ""' "$JEVCFG" 2>/dev/null)" = "jev-stored" ] \
  && ok "…and a field this script does not understand is PRESERVED (the laptop's store also carries 'model')" \
  || bad "the write dropped a field it did not understand: $(cat "$JEVCFG" 2>/dev/null)"
case "$BR_OUT" in
  *"DIFFERENT key"*) ok "…and the shadow is reported, so a rotation is diagnosable" ;;
  *) bad "a stored key shadows keys.env silently — an operator would rotate the wrong half: $BR_OUT" ;;
esac
# ⛔ THE LINE MUST NOT INVERT THE GATE'S PRECEDENCE (#2642 review). The first wording was a transplant
# of the provider-store line ("pi reads the STORE first", which is true there): it told the operator
# that `ask-owner.py` reads the STORE and "the stored value is the one used". `_key()` is ENV-FIRST —
# on the normal lane path, which sources `keys.env`, the FILE's value is the one used and the stored
# value is not. The two readers are SPLIT (lanes: file; a systemd unit or a hand-run scan: store), so
# "the stored value wins" cannot be the takeaway. The `DIFFERENT key` grep above passes on ANY
# wording, so this row is what pins the claim.
case "$BR_OUT" in
  *"reads the STORE, so the stored value is the one used"*) bad "the rotation line INVERTS the gate's order — _key() is env-first, so a lane uses the keys.env value, not the stored one: $BR_OUT" ;;
  *"a lane sources"*"the FILE's value is the one a lane uses"*) ok "…and it states the SPLIT readers instead of naming one winner (a lane reads the file, a clean-shell reader the store)" ;;
  *) bad "the rotation line names no precedence at all, so an operator cannot tell which value a lane uses: $BR_OUT" ;;
esac
printf '{"apiKey":"   "}\n' > "$JEVCFG"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$JEVKEYS" br ok normal --check
[ "$(jq -r '.apiKey // ""' "$JEVCFG" 2>/dev/null)" = "fake-jev-key" ] \
  && ok "a BLANK stored apiKey is repaired (a whitespace value is not a credential)" \
  || bad "a blank apiKey was accepted as configured, or the repair skipped it: $(cat "$JEVCFG" 2>/dev/null)"

say_case "the decision gate: a WRONG-TYPED apiKey is not a credential (#2642 review)"
# ⛔ `jev_store_state` used `| tostring`, so ANY non-null value — a number, an object, an array,
# `true` — rendered as non-empty text and the store answered `present`. The gate cannot score with
# one: `ask-owner.py::_key()` returns the RAW JSON value, so `0`/`{}` take the unkeyed branch and
# `{"a":1}`/`true` are sent as `Bearer {'a': 1}` / `Bearer True` and 401 — every question UNSCORED.
# MEASURED pre-fix: the box printed `jev: configured` and `CELL READY` over a dead owner queue and
# never repaired the store. A wrong-typed value must be `empty` (the REPAIR arm), the same rule
# `write_jev_store` already applies to what it writes.
for wrong in '{"apiKey":{"a":1},"model":"jev-stored"}' '{"apiKey":0}' '{"apiKey":["k"]}' '{"apiKey":true}'; do
  printf '%s\n' "$wrong" > "$JEVCFG"
  chmod 600 "$JEVCFG"
  printf '%s\n' "$TOK_BODY" > "$TOK"
  BR_ENV_FILE="$JEVKEYS" br ok normal --check      # this box's keys.env DOES deliver a usable key
  # ⛔ NO `rc` ASSERTION HERE, DELIBERATELY. The discriminating fact is the STORE'S POST-STATE: if a
  # wrong-typed value still read `present`, the repair arm is never reached and the store keeps a value
  # the gate cannot send. That is rc-independent, so this arm measures the fix rather than whether the
  # whole bring-up run can complete on this host (a box missing its harness worktree fails later, for
  # reasons unrelated to the decision gate — the sibling cases above own that rc).
  [ "$(jq -r '.apiKey // ""' "$JEVCFG" 2>/dev/null)" = "fake-jev-key" ] \
    && ok "…$wrong: the wrong-typed store is REPAIRED from keys.env, not read as 'present'" \
    || bad "…$wrong: the store still holds a value ask-owner.py cannot send, so it read as present: $(cat "$JEVCFG" 2>/dev/null)"
  case "$BR_OUT" in
    *"REPAIRED decision gate"*) ok "…$wrong: and the repair is REPORTED (not a silent rewrite)" ;;
    *) bad "…$wrong: the repair was silent: $BR_OUT" ;;
  esac
  case "$BR_OUT" in
    *"jev: configured"*) ok "…$wrong: and configured is claimed only AFTER the repair" ;;
    *) bad "…$wrong: the bring-up never reported the repaired store as configured: $BR_OUT" ;;
  esac
  # …and a field the script does not understand survives the repair, exactly as for the blank case.
  [ "$wrong" != '{"apiKey":{"a":1},"model":"jev-stored"}' ] \
    || { [ "$(jq -r '.model // ""' "$JEVCFG" 2>/dev/null)" = "jev-stored" ] \
           && ok "…and a field it does not understand ('model') is PRESERVED across the repair" \
           || bad "the wrong-typed repair dropped a field it did not understand: $(cat "$JEVCFG" 2>/dev/null)"; }
done
# The other half of the mapping: with NOTHING to repair from, the box is REFUSED — never certified on
# a store the gate cannot use, and never silently emptied of the value it holds.
printf '{"apiKey":{"a":1}}\n' > "$JEVCFG"
chmod 600 "$JEVCFG"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-nojev.env" br ok normal --check      # no decision-gate key anywhere to repair from
[ "$BR_RC" -ne 0 ] \
  && ok "…and with no key in keys.env a wrong-typed store REFUSES the box (not certified, not guessed)" \
  || bad "a store ask-owner.py cannot use certified the box with nothing to repair it from"
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness over a wrong-typed apiKey the gate cannot send" ;;
  *) ok "…does not claim CELL READY over a wrong-typed apiKey" ;;
esac
[ "$(jq -c '.apiKey' "$JEVCFG" 2>/dev/null)" = '{"a":1}' ] \
  && ok "…and the refused box's store is left EXACTLY as it was (no silent deletion of a credential file)" \
  || bad "the refusal rewrote or emptied a store it could not repair: $(cat "$JEVCFG" 2>/dev/null)"

say_case "the decision gate: an AMBIENT key is not a source, and the refusal says so"
rm -f "$JEVCFG"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-nojev.env" BR_EXTRA_ENV="TYPESAFE_API_KEY=sk_ambient_only" br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "an ambient-only key does not certify the box (a lane sources the FILE, not the shell)" \
                   || bad "the bring-up certified a cell whose only decision-gate key lives in an operator's shell"
case "$BR_OUT" in
  *"NOT in"*|*"ambient export reaches no lane"*) ok "…and the refusal names the near-miss, so the fix is obvious" ;;
  *) bad "an ambient-only key is refused with no explanation of why it does not count: $BR_OUT" ;;
esac
[ ! -e "$JEVCFG" ] && ok "…and the ambient value was NOT materialised into the store" \
                   || bad "the store was written from an ambient export — the image's stale-key class"

# ⛔ A BLANK KEY IN keys.env IS NOT AN AMBIENT EXPORT (#2642 review, same root). keys.env is sourced
# with `set -a`, so a blank value lands in this process — and the pre-fix ambient test took ANY
# non-empty `printenv` as "set in THIS shell but NOT in $ENV_FILE", so the box was told to put the key
# in the file it was already in. The box is correctly REFUSED either way; what this pins is that the
# remedy is not a circle.
rm -f "$JEVCFG"
printf 'DEEPSEEK_API_KEY=fake\nTYPESAFE_API_KEY="   "\n' > "$T/keys-blankjev.env"
printf '%s\n' "$TOK_BODY" > "$TOK"
BR_ENV_FILE="$T/keys-blankjev.env" br ok normal --check
[ "$BR_RC" -ne 0 ] && ok "a BLANK TypeSafe key in keys.env does not certify the box (a whitespace value is not a credential)" \
                   || bad "the bring-up certified a box whose only decision-gate value is whitespace"
case "$BR_OUT" in
  *"ambient export reaches no lane"*|*"but NOT in"*) bad "a BLANK value IN keys.env is reported as an AMBIENT export — the remedy it prints (put the key in the file) is what the operator already did: $BR_OUT" ;;
  *) ok "…and the refusal does not misreport a blank keys.env value as an ambient-only key" ;;
esac
case "$BR_OUT" in
  *"CELL READY"*) bad "CLAIMED readiness over a blank decision-gate value" ;;
  *) ok "…does not claim CELL READY over a blank decision-gate value" ;;
esac
[ ! -e "$JEVCFG" ] && ok "…and no store was minted from a blank value" \
                   || bad "a store was written from a blank keys.env value: $(cat "$JEVCFG" 2>/dev/null)"

# ── THE BOX'S REPO IS DERIVED, NEVER BAKED IN (agent-infra#2919) ────────────────────────────────
# MEASURED on cell 4, 2026-10-27 16:29–16:38Z against origin/main 0d443381: `cloud-cell-bringup.sh:76`
# assigned `REPO_SLUG="${REPO_SLUG:-daniel-ospina/tortoise}"`, and `check_dispatch` hands that value to
# the pre-flight as `OR` (the queue target). An agent-infra box was therefore refused provisioning THREE
# TIMES IN A ROW — `NOT PROVISIONABLE: $REPO is /home/cmux/agent-infra … NOT the queue target
# daniel-ospina/tortoise` — while every other leg reported `ok`; it passed only when the default was
# overridden by hand, and the box had been running a TORTOISE clone to compensate. The arms below pin
# the three things that failure needs: the slug is DERIVED from the checkout the box works, a
# declaration still wins, and a box that can say neither is refused BY NAME (never guessed at).
say_case "repo slug: DERIVED from the checkout's origin, never a repo name baked into the script"
# ⛔ THE MUTATION ARM, and it is asked of the SHIPPED FILE rather than of a mutant copy: restoring
# `REPO_SLUG="${REPO_SLUG:-daniel-ospina/tortoise}"` (or any other repo name used as a default) is the
# exact regression #2919 records, and this reddens on it. The pattern is anchored to an ASSIGNMENT
# (`^REPO_SLUG=`) so this file's own prose — which quotes the pre-fix line — cannot satisfy it.
if grep -Eq '^[[:space:]]*REPO_SLUG="?\$\{REPO_SLUG:-[A-Za-z0-9._-]+/[A-Za-z0-9._-]+' "$BRINGUP"; then
  bad "$BRINGUP still DEFAULTS REPO_SLUG to a repo name — that is #2919 itself (a wrong target by default for every other repo)"
else
  ok "the shipped script carries NO default repo name for REPO_SLUG"
fi
if grep -q '^repo_slug_resolve() {' "$BRINGUP" && grep -q '^check_repo_slug() {' "$BRINGUP"; then
  ok "…and the resolver it uses instead is present (repo_slug_resolve + check_repo_slug)"
else
  bad "the resolver is missing — nothing can derive the box's repo (agent-infra#2919)"
fi
# A REAL checkout per repo, because the subject IS what `git config` reports (see mk_checkout above).
mk_checkout "$T/slug/agent-infra" https://github.com/daniel-ospina/agent-infra.git slug-ai \
  && ok "fixture: an agent-infra checkout with a real 'origin'" \
  || bad "fixture: could not build the agent-infra checkout"
mk_checkout "$T/slug/tortoise" https://github.com/daniel-ospina/tortoise.git slug-t3 \
  && ok "fixture: a tortoise checkout with a real 'origin'" \
  || bad "fixture: could not build the tortoise checkout"
# The sourceable copy lives beside the CURRENT repo-slug.sh (the parser and the shape rule are used by
# name, so a fixture without them would test a degraded path instead of the shipped one).
LIB2919="$T/clean-bringup/cloud-cell-bringup.sh"
slug_drive() { # <declared-slug> <workdir> <declared-or>  → prints "<slug>|<source>|<rc>"
  CELL_HOME="$T/home" bash -c '. "$1"; out=""; rc=0; out="$(repo_slug_resolve "$2" "$3" "$4")" || rc=$?; printf "%s|%s|%s\n" "$(printf "%s\n" "$out" | sed -n 1p)" "$(printf "%s\n" "$out" | sed -n 2p)" "$rc"' \
    _ "$LIB2919" "$1" "$2" "$3" 2>&1
}
DERIVED="$(slug_drive "" "$T/slug/agent-infra" "")"
case "$DERIVED" in
  "daniel-ospina/agent-infra|derived from "*"'origin'|0") ok "an undeclared agent-infra box derives ITS own repo from WORKDIR's origin" ;;
  *"daniel-ospina/tortoise"*) bad "an undeclared agent-infra box resolved to TORTOISE — the #2919 defect is back: $DERIVED" ;;
  *) bad "the slug was not derived from the checkout's origin: $DERIVED" ;;
esac
# ⛔ NON-VACUITY: the same call on another checkpoint of the fleet must answer THAT repo, so the arm
# above cannot be satisfied by a resolver that always says agent-infra.
DERIVED_T3="$(slug_drive "" "$T/slug/tortoise" "")"
case "$DERIVED_T3" in
  "daniel-ospina/tortoise|derived from "*"'origin'|0") ok "…and a tortoise checkout derives tortoise (non-vacuity: the answer is measured, not fixed)" ;;
  *) bad "a tortoise checkout did not derive tortoise: $DERIVED_T3" ;;
esac
# ⛔ `repo-slug.sh`'s own recorded rule: "An explicit OR in the environment … still WINS … but the default
# is derived, never guessed". A declaration must never be silently overridden by whatever tree happens to
# be on the box — that is the same silent override #2919 measured, one direction over.
DECL="$(slug_drive "daniel-ospina/agent-infra" "$T/slug/tortoise" "")"
case "$DECL" in
  "daniel-ospina/agent-infra|declared in REPO_SLUG|0") ok "a declared REPO_SLUG WINS over a different checkout's origin" ;;
  *) bad "a declared REPO_SLUG lost to the checkout's origin (or was not reported as the source): $DECL" ;;
esac
DECL_OR="$(slug_drive "" "$T/slug/tortoise" "daniel-ospina/agent-infra")"
case "$DECL_OR" in
  "daniel-ospina/agent-infra|declared in OR|0") ok "a declared OR is arm 1b — it wins too, and says so" ;;
  *) bad "a declared OR was ignored or misreported: $DECL_OR" ;;
esac
# ⛔ THE ARM #2919 ASK 1 EXISTS FOR: with nothing declared and nothing to derive, the answer is a
# REFUSAL, never a guess. A repo name here is the defect, so this arm fails on any answer that is one.
NOTHING="$(slug_drive "" "$T/slug/absent" "")"
case "$NOTHING" in
  "||1") ok "with nothing declared and no checkout, the resolver REFUSES instead of guessing a repo" ;;
  *) bad "the resolver invented an answer with nothing to resolve: $NOTHING" ;;
esac
BADPIN="$(slug_drive "acme/wid get" "" "")"
case "$BADPIN" in
  "||2") ok "a pin that is not an <owner>/<name> is rc 2 (a config error), not a silent fallback" ;;
  *) bad "a malformed pin was not refused as a config error: $BADPIN" ;;
esac
case "$(slug_drive '*' "" "")" in
  "||2") ok "…and the wildcard '*' is refused, so it cannot reach repo_identity_scan as the ANY-REPO exemption" ;;
  *) bad "REPO_SLUG='*' passed validation — every repo under a generic name would read clean: $(slug_drive '*' '' '')" ;;
esac
# ── the refusal NAMES the remedy, and never the wrong-repo one (agent-infra#2919 ask 2) ──────────
# The pre-fix message an agent-infra operator got was the PRE-FLIGHT's, whose only remedy was
# `fix: set REPO=<a checkout of daniel-ospina/tortoise>` — i.e. fetch another repo and grade its issues
# from this box, which is the mis-target #1901 and the GH_REPO class (#2235) exist to prevent.
# ⛔ `env -u REPO_SLUG -u OR` IS LOAD-BEARING: this suite's own environment may carry either (a cell
# exports them to every child), and a run that inherited one would take arm 1 and never reach the
# refusal — the arm would then assert on a resolution it did not exercise.
REFUSAL="$(env -u REPO_SLUG -u OR CELL_HOME="$T/home" WORKDIR="$T/slug/absent" \
  bash -c '. "$1"; check_repo_slug; echo "rc=$?"' _ "$LIB2919" 2>&1)"
case "$REFUSAL" in
  *"REPO_SLUG=<owner/name of the repo THIS BOX is for>"*) ok "the refusal names the declaration that fixes it (REPO_SLUG=<this box's repo>)" ;;
  *) bad "the refusal does not name REPO_SLUG — the operator is left to invent a remedy: $REFUSAL" ;;
esac
case "$REFUSAL" in
  *"set REPO=<"*) bad "the refusal offers the WRONG-REPO remedy (point REPO at another checkout) — that is #2919 ask 2: $REFUSAL" ;;
  *) ok "…and it does NOT invite the operator to point REPO at another repo's checkout" ;;
esac
case "$REFUSAL" in
  *"rc=0"*) bad "the box was CERTIFIED with no repo at all: $REFUSAL" ;;
  *) ok "…and a box with no resolvable repo is refused, not certified" ;;
esac
# The whole point of the change: an undeclared agent-infra box now RESOLVES and publishes it.
# Driven from a FILE rather than nested `bash -c` quoting: the subject is "does a CHILD process see the
# value", so the child has to be a real one, and a quoting accident inside the arm would read as a
# product failure.
cat > "$T/publish-probe.sh" <<'PROBE'
. "$1"
check_repo_slug >/dev/null 2>&1 || { printf 'rc=%s' "$?"; exit 0; }
printf 'rc=0 slug=[%s] exported=[%s]' "$REPO_SLUG" "$(sh -c 'printf %s "$REPO_SLUG"')"
PROBE
PUBLISHED="$(env -u REPO_SLUG -u OR CELL_HOME="$T/home" WORKDIR="$T/slug/agent-infra" \
  bash "$T/publish-probe.sh" "$LIB2919" 2>&1)"
case "$PUBLISHED" in
  "rc=0 slug=[daniel-ospina/agent-infra]"*) ok "check_repo_slug publishes the derived value ($PUBLISHED)" ;;
  *) bad "the derived slug was not published: $PUBLISHED" ;;
esac
case "$PUBLISHED" in
  *"exported=[daniel-ospina/agent-infra]") ok "…and EXPORTS it, so the pre-flight and the supervisor's children see it" ;;
  *) bad "the derived slug is not exported — a child would fall back to its own idea of the repo: $PUBLISHED" ;;
esac
# ── the DISPATCH refusal (rc 3), the message the issue actually measured (ask 2) ─────────────────
# A stub harness whose pre-flight refuses the way the real one does on a queue/checkout mismatch. The
# subject is the FATAL the operator reads, not the pre-flight's own text (which has its own suite).
mkdir -p "$T/harness-refuse"
cat > "$T/harness-refuse/refresh-candidates.sh" <<'STUBREF'
#!/bin/bash
printf '%s\n' '[refresh] NOT PROVISIONABLE: $REPO is /home/cmux/agent-infra, whose origin is … — NOT the queue target daniel-ospina/tortoise'
exit 3
STUBREF
DISPATCH_REF="$(CELL_HOME="$T/home" HARNESS="$T/harness-refuse" WORKDIR="$T/slug/agent-infra" REPO_SLUG="daniel-ospina/tortoise" \
  bash -c '. "$1"; check_dispatch; echo "rc=$?"' _ "$LIB2919" 2>&1)"
case "$DISPATCH_REF" in
  *"REPO_SLUG='daniel-ospina/tortoise'"*) ok "the dispatch refusal NAMES the queue target it used, so the operator can tell which side is wrong" ;;
  *) bad "the dispatch refusal does not name the queue target it used: $DISPATCH_REF" ;;
esac
case "$DISPATCH_REF" in
  *"set REPO_SLUG=<that repo's owner/name>"*) ok "…and names REPO_SLUG as the remedy when this box is for another repo" ;;
  *) bad "the dispatch refusal offers no REPO_SLUG remedy — an agent-infra box gets no way out: $DISPATCH_REF" ;;
esac
case "$DISPATCH_REF" in
  *"DO NOT fix this by pointing REPO at a checkout of another repo"*) ok "…and REFUSES the wrong-repo remedy in words (the mis-target #1901 exists to prevent)" ;;
  *) bad "the dispatch refusal does not warn against pointing REPO at another repo — that is what made an agent-infra cell grade tortoise work: $DISPATCH_REF" ;;
esac
# ── END TO END through the SHIPPED pre-flight: the pairing the derivation produces is ACCEPTED ────
# The arms above test the resolver; this one runs the REAL `refresh-candidates.sh --check` to prove the
# value it produces passes the very comparison that refused the box (the origin pairing, #1901). It is
# the non-vacuity arm for the whole change: a resolver whose answer the pre-flight still refuses would
# satisfy every arm above and fix nothing.
PREFLIGHT="$HERE/orchestrator-harness/refresh-candidates.sh"
if [ -f "$PREFLIGHT" ]; then
  PF_DERIVED="$(REPO="$T/slug/agent-infra" OR="$(slug_drive "" "$T/slug/agent-infra" "" | cut -d'|' -f1)" \
    O="$T/pf-derived" bash "$PREFLIGHT" --check 2>&1)" || true
  case "$PF_DERIVED" in
    *"NOT the queue target"*) bad "the pre-flight REFUSED the pairing its own derivation produces — the box still cannot be provisioned: $(printf '%s' "$PF_DERIVED" | tr '\n' ' ' | cut -c1-300)" ;;
    *) ok "the REAL pre-flight accepts the derived pairing (the origin comparison that refused cell 4 is passed)" ;;
  esac
  # AND THE OTHER DIRECTION, so a pre-flight that simply stopped comparing could not satisfy the arm above.
  PF_MISMATCH="$(REPO="$T/slug/agent-infra" OR="daniel-ospina/tortoise" O="$T/pf-mismatch" \
    bash "$PREFLIGHT" --check 2>&1)" || true
  case "$PF_MISMATCH" in
    *"NOT the queue target"*) ok "…and it still REFUSES a queue target that is a different repo (the check is not inert)" ;;
    *) bad "a genuinely mismatched queue target was not refused — the pairing check went inert: $(printf '%s' "$PF_MISMATCH" | tr '\n' ' ' | cut -c1-300)" ;;
  esac
  # …and its remedy names BOTH directions, never the wrong-repo one alone (ask 2 for the pre-flight).
  case "$PF_MISMATCH" in
    *"set REPO_SLUG=<that repo's owner/name>"*) ok "…and its remedy names REPO_SLUG first, not 'clone the other repo'" ;;
    *) bad "the pre-flight's remedy still offers only 'set REPO=<a checkout of …>': $(printf '%s' "$PF_MISMATCH" | tr '\n' ' ' | cut -c1-300)" ;;
  esac
else
  bad "missing $PREFLIGHT — the end-to-end pairing arm cannot run"
fi

# ── #4414 (Track 4): advisory read-only cell-dns-diag.sh after curl succeeds ────────────────────
say_case "advisory cell-dns-diag.sh: ok on healthy resolv.conf, WARN-only on 0-nameserver anomaly"
DNS_OK_CONF="$T/dns-ok.conf"
DNS_BAD_CONF="$T/dns-bad.conf"
printf '  nameserver 8.8.8.8 # primary\n' > "$DNS_OK_CONF"
printf '# empty\nnameserver # comment only\n' > "$DNS_BAD_CONF"
# Healthy resolv.conf (with indentation & inline comment) + explicit empty HOSTS="" -> ok line logged
DNS_OK_OUT="$( ( unset DOCTOR_DNS_DIAG; CELL_DNS_DIAG_RESOLV_CONF="$DNS_OK_CONF" CELL_DNS_DIAG_HOSTS="" \
  bash "$HERE/lib/cell-dns-diag.sh" ) 2>&1 )"; DNS_OK_RC=$?
[ "$DNS_OK_RC" -eq 0 ] && case "$DNS_OK_OUT" in *"nameservers=1 (8.8.8.8)"*"hosts: skipped"*) true ;; *) false ;; esac \
  && ok "cell-dns-diag.sh: healthy resolv.conf (indented + inline comment) & empty HOSTS exits 0" \
  || bad "cell-dns-diag.sh: healthy case failed (rc=$DNS_OK_RC) — $DNS_OK_OUT"
# 0-nameserver anomaly (including 'nameserver # comment only') -> exits 1 with WARN
DNS_BAD_OUT="$( ( unset DOCTOR_DNS_DIAG; CELL_DNS_DIAG_RESOLV_CONF="$DNS_BAD_CONF" CELL_DNS_DIAG_HOSTS="" \
  bash "$HERE/lib/cell-dns-diag.sh" ) 2>&1 )"; DNS_BAD_RC=$?
[ "$DNS_BAD_RC" -eq 1 ] && case "$DNS_BAD_OUT" in *"WARN"*"nameservers=0"*) true ;; *) false ;; esac \
  && ok "cell-dns-diag.sh: 0-nameserver resolv.conf exits 1 with WARN nameservers=0" \
  || bad "cell-dns-diag.sh: 0-nameserver case failed (rc=$DNS_BAD_RC) — $DNS_BAD_OUT"
# Unreadable resolv.conf -> UNMEASURED, exits 0 (graceful)
DNS_MISS_OUT="$( ( unset DOCTOR_DNS_DIAG; CELL_DNS_DIAG_RESOLV_CONF="$T/no-such-resolv.conf" CELL_DNS_DIAG_HOSTS=none \
  bash "$HERE/lib/cell-dns-diag.sh" ) 2>&1 )"; DNS_MISS_RC=$?
[ "$DNS_MISS_RC" -eq 0 ] && case "$DNS_MISS_OUT" in *"UNMEASURED"*) true ;; *) false ;; esac \
  && ok "cell-dns-diag.sh: unreadable resolv.conf exits 0 with UNMEASURED" \
  || bad "cell-dns-diag.sh: unreadable case failed (rc=$DNS_MISS_RC) — $DNS_MISS_OUT"
# End-to-end check_network in cloud-cell-bringup.sh: WARN-only on anomaly (must NOT fail bring-up)
DNS_BR_OUT="$( ( unset DOCTOR_DNS_DIAG; CELL_DNS_DIAG_RESOLV_CONF="$DNS_BAD_CONF" CELL_DNS_DIAG_HOSTS=none \
  PATH="$STUB:$PATH" CURL_STUB_MODE=normal bash -c '
    BRINGUP_SELF_DIR="'"$HERE"'"
    ok() { echo "OK: $*"; }
    warn() { echo "WARN: $*"; }
    die() { echo "DIE: $*"; exit 1; }
    eval "$(awk "/^check_network\(\)/,/^}/" "'"$BRINGUP"'")"
    check_network
  ' ) 2>&1 )"; DNS_BR_RC=$?
[ "$DNS_BR_RC" -eq 0 ] && case "$DNS_BR_OUT" in *"OK: network: github.com 200"*"WARN: network dns-diag anomaly (rc=1):"*"nameservers=0"*) true ;; *) false ;; esac \
  && ok "bringup check_network: emits advisory WARN on dns-diag anomaly without failing bring-up (rc=0)" \
  || bad "bringup check_network: anomaly handling unexpected (rc=$DNS_BR_RC) — $DNS_BR_OUT"

# ── #4672: real offline Node in bring-up retry preserves local edits & rollback suppression ────
say_case "bring-up layer retry preserves edited skill and suppressed rollback (#4672)"
# Restore healthy cell credentials cleared by the earlier #2642 negative decision-gate arms.
printf 'DEEPSEEK_API_KEY=fake\nTYPESAFE_API_KEY=fake-jev-key\n' > "$T/keys.env"
_repo_root="$(cd "$HERE/.." && pwd)"
_br_skills="$T/home/.pi/agent/skills"
if [ -f "$_br_skills/tortoise-decide/SKILL.md" ]; then
  ok "real offline Node installed tortoise-decide/SKILL.md during clean bring-up"
  cp "$_br_skills/tortoise-decide/SKILL.md" "$T/td-orig.md"
  printf '\n# bringup-local-edit\n' >> "$_br_skills/tortoise-decide/SKILL.md"
  repin_from_layer_checkout
  br ok normal --check
  if [ "$BR_RC" -ne 0 ] && grep -q '# bringup-local-edit' "$_br_skills/tortoise-decide/SKILL.md" && grep -q 'local_edits' <<<"$BR_OUT"; then
    ok "bring-up retry failed with local_edits and preserved locally edited skill (#4672)"
  else
    bad "bring-up retry did not refuse with local_edits or overwrote locally edited skill (rc=$BR_RC): $BR_OUT"
  fi
  cp "$T/td-orig.md" "$_br_skills/tortoise-decide/SKILL.md"
  _rb_rc=0
  _rb_out="$(node "$_repo_root/scripts/sync-tortoise-skills.mjs" --rollback "$_br_skills" --repo "$_repo_root" 2>&1)" || _rb_rc=$?
  if [ "$_rb_rc" -eq 0 ]; then
    repin_from_layer_checkout
    br ok normal --check
    if [ "$BR_RC" -ne 0 ] && grep -q 'revision_suppressed' <<<"$BR_OUT"; then
      ok "bring-up retry refused to silently reapply rolled-back revision (#4672)"
    else
      bad "bring-up retry did not refuse with revision_suppressed (rc=$BR_RC): $BR_OUT"
    fi
  else
    bad "managed skills rollback failed before retry (rc=$_rb_rc): $_rb_out"
  fi
else
  bad "real offline Node did not install $_br_skills/tortoise-decide/SKILL.md"
fi

echo "── Summary ───────────────────────────────────────────────────────"
echo "  PASS=$PASS FAIL=$FAIL SKIPPED=$SKIP"
if [ "$SKIP" -gt 0 ]; then
  echo "  ⚠️  $SKIP case(s) SKIPPED above — the fail-closed removal contract was NOT exercised on this"
  echo "      host. A green run here is partial coverage, not a verified contract."
fi
[ "$FAIL" -eq 0 ] || { echo "  ❌ FAILURES — fix and re-run"; exit 1; }
if [ "$SKIP" -gt 0 ]; then
  echo "  ⛔ $SKIP contract case(s) were SKIPPED: this host cannot exercise the fail-closed removal"
  echo "     contract (root bypasses directory permissions). That is NOT a pass — run as a non-root"
  echo "     user. Exiting non-zero so a green shard can never mean 'unverified'."
  exit 1
fi
echo "  ✅ all checks passed"
exit 0
