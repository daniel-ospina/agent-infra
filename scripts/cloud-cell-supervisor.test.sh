#!/usr/bin/env bash
# cloud-cell-supervisor.test.sh — the regression contract for agent-infra#1713 and agent-infra#1711.
#
# §1–§6 cover agent-infra#1713: $ENV_FILE (keys.env) is SOURCED into the running shell, so a
# top-level `exit`/`exec` in it ends the CALLER. Measured before the fix, with keys.env = `exit 0`:
#
#     $ bash scripts/cloud-cell-supervisor.sh status   # -> no output
#     rc=0
#     $ bash scripts/cloud-cell-supervisor.sh check    # -> no output
#     rc=0
#     $ bash scripts/cloud-cell-supervisor.sh start    # -> no output
#     rc=0        # NO session created, and no error
#
# `start` therefore reported success having started nothing — a FALSE GREEN on the one command that
# launches a cell, and a cell that "started" is indistinguishable from a working one until the work
# does not happen. This suite drives the SHIPPED scripts end-to-end (not a re-implementation of the
# guard: a check that re-implements the logic passes on the broken copy too) and asserts:
#
#   * every subcommand that cannot do its job returns NON-ZERO and says why;
#   * `start` never prints "controller started" without a session;
#   * a NORMAL keys.env is unaffected, including one whose last line is a failing command
#     (a completion guard that refused that would be a false block);
#   * the same root in cloud-cell-bringup.sh `--check` is refused (it exited 0 with no `CELL READY`).
#
# §7 covers agent-infra#1711: the merge authority key reaches the CONTROLLER but not the merge
# WORKERS, which orch-loop.sh spawns through a SECOND tmux boundary — so `cmd_check` could print ok
# while every review was recorded UNSIGNED.
#
# Hermetic: temp HOME + temp state dir, no network, and no session on the OPERATOR's tmux server.
# §1–§3 are refused while sourcing, before any tmux call; §4–§5 issue only read-only
# `tmux has-session`/`tmux ls` against the default server; §6 stubs tmux; and §7's optional real-tmux
# half uses private `tmux -L` servers that the EXIT trap kills.
# Run:  bash scripts/cloud-cell-supervisor.test.sh

set -uo pipefail

# #2235: the suite must not inherit an ambient repo selector. gh gives `GH_REPO` precedence over the
# checkout for every call that omits `--repo`, so a value exported by the developer's shell (or by a
# cell's keys.env) would be compared against every fixture checkout's origin and redden unrelated arms
# — and would let this harness carry the very defect the new conformance arm exists to catch.
unset GH_REPO
# ⛔ THE SAME RULE FOR `ORCH_FOREGROUND`, AND IT IS NOT COSMETIC (#2093). The fleet's own controller
# exports `ORCH_FOREGROUND=1` to every lane it spawns, so a suite run from a lane — the normal place
# this contract is run — inherited =1 and every `start` arm took the SERVICE-MANAGER path
# (`foreground_handover`) instead of the operator path these arms are about. Measured 2026-11-09 on
# this box: with the ambient value left in place, `start` hung on a fixture session for the whole
# orphan bound and the suite never finished (killed at 1800 s), and four unrelated arms reddened with
# "never reached the launch" / "could not recover the command string" — none of them about the code
# under test. A contract that cannot be run where the work happens grades nothing, so the caller
# variable is pinned to the OPERATOR shape here, exactly as GH_REPO is stripped above.
unset ORCH_FOREGROUND

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# SUP may be OVERRIDDEN so the suite can be run against another copy of the supervisor — that is how
# a new refusal is shown to be NON-VACUOUS (run the suite against the PRE-fix script and watch the new
# arms, and only the new arms, go red). Default is the shipped script.
SUP="${SUP:-$HERE/cloud-cell-supervisor.sh}"
BOUNDED="$HERE/lib/bounded.sh"
[ -s "$BOUNDED" ] || { echo "FATAL: missing $BOUNDED — required for bounded FIFO probes"; exit 1; }
# shellcheck source=scripts/lib/bounded.sh
. "$BOUNDED"
TB_TIMEOUT_FORCE_INTERNAL=1 tb_resolve_timeout
# ⛔ THE WORKER SET IS DERIVED FROM THE SHIPPED SUPERVISOR, ONCE, AND EVERY FIXTURE SEEDS *THIS* LIST.
# Four fixtures used to mirror the list by hand, so adding two workers (#2029) produced 52 unrelated
# `start` failures — and a parity CHECK over hand-written copies was itself a false PASS (it silently
# skipped the §7 fixture, which authored orch-loop.sh separately, and drift there still reddened 16
# start arms while the check stayed green — proven by measurement). Deriving the list makes the drift
# IMPOSSIBLE rather than detected.
SEED_WORKERS="$(sed -n 's/^  for w in \(.*\); do$/\1/p' "$SUP" | head -1)"
if [ -z "$SEED_WORKERS" ]; then
  echo "FATAL: cannot parse cmd_check's required-worker list out of $SUP — the fixtures below would"
  echo "       seed NOTHING and every start arm would pass vacuously."
  exit 1
fi
# ⛔ THE LANDING-RAIL SET IS DERIVED FROM THE SHIPPED SUPERVISOR TOO (#2176), for the same reason and
# by the same rule: a hand-written copy of the rail's closure in a fixture would let the supervisor
# grow a fifth rail file while every fixture kept seeding four — and the arms would then exercise an
# INCOMPLETE rail refusal instead of the delivery they describe. `rail_names()` is one printf line on
# purpose (its own comment says so: the list IS the closure), so it parses the same way SEED_WORKERS
# does. A parse that yields nothing is FATAL, not empty: an empty set makes every rail assertion
# below vacuous while the suite reports green.
# One parser for every one-line `printf <fmt> <list>` accessor in the shipped supervisor: the list IS
# the declaration, so a suite that copies it by hand is a suite that drifts (measured: `#2029` added two
# workers and 52 `start` arms died with "worker scripts missing", and `#4105` added a recorder sibling
# that reached no fixture at all). A parse that yields nothing is FATAL at the call site, never empty.
_one_line_printf_list() { # <function name>
  awk -v fn="$1" '
    index($0, fn "()") == 1 {
      i = index($0, "printf"); if (!i) next
      rest = substr($0, i)
      sub(/^printf[^ ]* +'"'"'[^'"'"']*'"'"' +/, "", rest)
      sub(/;[[:space:]]*}[[:space:]]*$/, "", rest)
      print rest; exit }' "$SUP"
}
RAIL_FILES="$(_one_line_printf_list rail_names)"
if [ -z "$RAIL_FILES" ]; then
  echo "FATAL: cannot parse rail_names() out of $SUP — the landing-rail assertions below would test"
  echo "       NOTHING and every fixture would seed an empty rail."
  exit 1
fi
# ⛔ THE RECORDER'S DECLARED SIBLINGS, DERIVED THE SAME WAY (#4105). `recorder_libs()` is the one list
# `cmd_check` probes and `start` provisions; a fixture that seeds only `diff-normalize.py` — the shape
# every fixture in this file had before #4105 — is REFUSED by the shipped `cmd_check` for the sibling
# the arm under test is not about, so the arms would silently become assertions about the refusal.
# Seeding the derived set is what makes each fixture a CELL again rather than a partial copy.
RECORDER_LIBS="$(_one_line_printf_list recorder_libs)"
if [ -z "$RECORDER_LIBS" ]; then
  echo "FATAL: cannot parse recorder_libs() out of $SUP — every fixture below would seed an incomplete"
  echo "       recorder pair, and the shipped cmd_check would refuse it before the arm under test."
  exit 1
fi
stub_recorder_libs() { # <dir that holds lib/> — one stub per DECLARED sibling of record-review.sh
  local _n
  mkdir -p "$1/lib" || return 1
  for _n in $RECORDER_LIBS; do
    printf '#!/usr/bin/env python3\n' > "$1/lib/$_n" || return 1
    chmod +x "$1/lib/$_n" || return 1
  done
}
# Each seed site calls this; it records the SITE (not a counter) because several sites run inside a
# `( … )` subshell — the #1989 arms — where an incremented variable would be discarded on exit.
seed_site() { printf '%s\n' "${BASH_SOURCE[0]}:$1" >> "$SEED_LOG" 2>/dev/null || true; }
BRINGUP="$HERE/cloud-cell-bringup.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }

# ⛔ EVERY MODULE A CARRIER HARD-REQUIRES MUST BE IN THE SUPERVISOR'S REQUIRED-WORKER LIST (review
# round 6, P1 — the defect was live and the comment claiming it fixed was not). `lane.sh:75/79/97/134`,
# `fix-one.sh:54/69/73`, `merge-one.sh`, `adopt-fix.sh` and `dispatch-merge.sh` each `. "$SELF/<mod>"`
# and `exit 78` when it is missing — so a deployment WITHOUT that module dies at the first lane start.
# `cmd_check` is the box's own answer to "can this cell run a controller", and a module missing from
# its list made it answer YES about a box where every lane refuses: a FALSE PASS of exactly the kind
# this file exists to prevent. The list had `gate-policy.sh` added while `spawn-gate.sh` — same class,
# added by the same change — was left out, and no arm connected the two, so the comment above the
# loop asserted a requirement the loop did not carry.
# ⛔ THE EXPECTED SIDE IS DERIVED, BOTH WAYS: the carriers are read for what they source (never
# re-typed here), and the shipped list is parsed out of $SUP — so neither copy can drift silently.
# It is an INCLUSION, not an equality: a worker that no carrier sources (a controller-owned script)
# belongs in the list and must not be reddened by this arm.
# NB: the carriers live one directory down from $SUP, so the two sides are read from DIFFERENT paths on
# purpose — `$SUP` is the script under test (overridable), the carriers are always this tree's.
_CARRIERS="$HERE/orchestrator-harness"
_REQ=""
for _c in lane fix-one merge-one adopt-fix dispatch-merge nonblocking-dispatch; do
  [ -f "$_CARRIERS/$_c.sh" ] || continue
  while IFS= read -r _m; do
    [ -n "$_m" ] || continue
    case " $_REQ " in *" $_m "*) ;; *) _REQ="$_REQ $_m" ;; esac
  done < <(sed -n 's/^\. "\$SELF\/\([A-Za-z0-9._-]*\.sh\)".*/\1/p' "$_CARRIERS/$_c.sh")
done
_REQ="${_REQ# }"
_REQMISS=""
for _m in $_REQ; do
  case " $SEED_WORKERS " in *" $_m "*) ;; *) _REQMISS="$_REQMISS $_m" ;; esac
done
[ -n "$_REQ" ]; rc=$?
[ "$rc" -eq 0 ] && ok "the carriers' hard-required modules were read from lane/fix-one/merge-one/adopt-fix/dispatch-merge ($_REQ) — the parity arm below is not vacuous" \
  || bad "could not read ANY \`. \$SELF/<mod>\` source from the carriers — the parity arm below would pass on nothing"
[ -z "$_REQMISS" ]; rc=$?
[ "$rc" -eq 0 ] && ok "every module a carrier HARD-REQUIRES is in cmd_check's required-worker list (${_REQ// /, }) — a box missing one cannot read as 'CELL CAN RUN A CONTROLLER'" \
  || bad "cmd_check's required-worker list is MISSING a module a carrier exits 78 without:${_REQMISS} — the box would pass check and every lane would refuse at startup"

T="$(mktemp -d "${TMPDIR:-/tmp}/cloud-cell-test.XXXXXX")"
SEED_LOG="$T/seed-sites"; : > "$SEED_LOG"
# ⛔ HERMETIC means the CALLER's environment must not decide a fixture. agent-infra#1901 makes `OR`
# (the queue's owner/repo) a VALIDATED INPUT — derived from the checkout unless declared — so an
# ambient `OR` in a developer's shell would be judged against every fixture checkout (which carries a
# tortoise remote) and turn unrelated arms red. (Measured: an ambient `OR=daniel-ospina/agent-infra`
# reddened 46 arms of §7–§11 that have nothing to do with the queue.) `TORTOISE_REPO`/`TORTOISE` are
# cleared for the same reason: §8's arms set them EXPLICITLY per call, so only those cases see them.
# #2235 ADDS `GH_REPO` TO THIS LINE for exactly the same reason, one selector over: gh gives an
# ambient `GH_REPO` precedence over the checkout for every call that omits `--repo`, so an inherited
# value from the developer's shell (a cell's keys.env exported one) would be compared against every
# fixture checkout's origin — turning the new conformance arm red on arms that have nothing to do
# with the repo, and, worse, letting the harness carry the very defect under test.
unset OR TORTOISE_REPO TORTOISE GH_REPO
# §7's optional real-tmux half starts private servers (`tmux -L <socket>`); they are killed here so
# no server survives the suite. The stub half needs no cleanup beyond $T.
AI1711_SOCKS=""
ai1711_cleanup() {
  local s
  [ -n "${AI1711_SOCKS:-}" ] || return 0
  for s in $AI1711_SOCKS; do
    tmux -L "$s" kill-server >/dev/null 2>&1 || true
    # ⛔ `kill-server` leaves the SOCKET FILE behind (verified on this box), so every run leaked one
    # 0-byte inode per private server into `tmux-<uid>` and 2 144 had accumulated when this was
    # measured (review round 3). Removing it makes a suite run a no-op on the operator's /tmp.
    rm -f "${TMPDIR:-/tmp}/tmux-$(id -u)/$s" "/tmp/tmux-$(id -u)/$s" 2>/dev/null || true
  done
}
trap 'tb_watchdogs_reap; tb_bound_cleanup; ai1711_cleanup; tmux kill-session -t "=${DOCTOR_SESSION:-cell-doctor}" 2>/dev/null || true; rm -rf "$T"' EXIT
# ⛔ A DOCTOR SESSION NAME IS MACHINE-SCOPED (`cell-doctor` by default), so a session left by ANOTHER
# cell on this box — or by a previous run of this suite — is indistinguishable from this fixture's by
# name alone. Every fixture therefore pins a UNIQUE name, and one stale default-name session from an
# earlier run is cleared once, so a foreign session cannot decide an arm (the supervisor now refuses to
# bless a doctor session it cannot prove is its own — agent-infra#1989 — and that refusal must be
# exercised deliberately, not by accident).
export DOCTOR_SESSION="cell-doctor-test-$$"
tmux kill-session -t "=cell-doctor" 2>/dev/null || true
# ⛔ THE SERVICE SEAM IS PINNED AWAY FROM THIS BOX (#2402). `cloud-cell-supervisor.sh` now asks whether a
# controller SERVICE is installed and enabled, and delegates `start`/`stop` to the service manager when it
# is. That answer is MACHINE state (`/etc/systemd/system`, `$HOME/.config/systemd/user`), so on a cell
# where the controller is service-managed — the state #2402 exists to create — this suite would drive the
# REAL unit: `start` would start the production dispatcher and `stop` would stop it, from a test.
# Every invocation below inherits these exports (no `env -i` wraps the supervisor), so one pin covers all
# of them; the arms that exercise service mode live in `install-controller-service.test.sh`, which points
# both dirs at its own fixtures.
export CONTROLLER_SYSTEM_UNIT_DIR="$T/no-system-units" CONTROLLER_USER_UNIT_DIR="$T/no-user-units"

for f in "$SUP" "$BRINGUP"; do
  [ -f "$f" ] && ok "shipped script present: $(basename "$f")" || { bad "missing $f"; exit 1; }
done

# sup <cmd> — run the real supervisor against $T/keys.env, capturing rc in SUP_RC and output in SUP_OUT.
#
# ── a HERMETIC, agent-infra-shaped git repo (agent-infra#1745) ───────────────────────────────────
# The provenance gate compares the harness tree against a git REF, so a fixture harness must BE a git
# tree carrying an origin/main — and it has to be a LOCAL one. Pointing the gate at the real checkout
# would make the suite reach the network, write worktrees into the operator's repo, and prune ITS
# worktree records (the `git worktree prune` path). This builds a throwaway repo whose
# scripts/orchestrator-harness/ carries the required worker scripts, a BARE origin (so a real
# `git fetch` runs), and hands out detached worktrees at origin/main to check.
AI="$T/ai"; AI_ORIGIN="$T/ai-origin.git"
ai_init_repo() {
  git init -q "$1"
  git -C "$1" config user.email test@test.local
  git -C "$1" config user.name test
  git -C "$1" config commit.gpgsign false
  git -C "$1" commit -q --allow-empty -m base
  # ⛔ agent-infra#1901: the queue's repo is DERIVED from the checkout's `origin` remote, and a pair
  # that cannot be READ is refused — so a fixture checkout must carry one. Tortoise is the repo this
  # default used to be hard-coded to, so every fixture keeps the queue target it had before the
  # derivation existed (no fixture's behaviour changes; only where the value comes from does).
  git -C "$1" remote add origin https://github.com/daniel-ospina/tortoise.git
}
ai_worktree() { git -C "$AI" worktree add -q --detach "$1" origin/main; }
# A real, RESOLVING commit prefix — `pinsha <repo> <hex-len> [ref]`. A test that hand-builds a pin
# root MUST name its pins after REAL commits: `pin_entry_owned` (the delete authority) requires the
# name to resolve in $HARNESS_REPO, because `apply` names a pin after a commit. An invented name — the
# old fixture's `000000000000` — is exactly the class the content test exists to REFUSE, so a fixture
# using one would be testing the bug it is meant to catch.
pinsha() { git -C "$1" rev-parse --short="${2:-12}" "${3:-HEAD}"; }
make_ai_repo() {
  local w
  git init -q --bare "$AI_ORIGIN"
  git init -q "$AI"
  git -C "$AI" config user.email test@test.local
  git -C "$AI" config user.name test
  git -C "$AI" config commit.gpgsign false
  mkdir -p "$AI/scripts/orchestrator-harness"
  seed_site "$LINENO"; for f in $SEED_WORKERS; do
    : > "$AI/scripts/orchestrator-harness/$f"
  done
  # $SEED_WORKERS is parsed from the SHIPPED supervisor at the top of this file, so this fixture
  # cannot silently fall behind cmd_check's required set the way it did when #2029 added two workers
  # (52 `start` arms died with "worker scripts missing from $O" instead of ONE assertion naming the
  # drift). The check near the summary pins that no fixture reintroduces a hand-written list.

  # ⛔ the REAL launcher module (agent-infra#2210), not an empty placeholder: `start`'s unattended
  # prune asks it for the worker census, and an empty copy can only answer "unknown" — which makes
  # that arm skip the prune in BOTH cases and tests nothing.
  cp "$(dirname "$SUP")/orchestrator-harness/worker-terminal.sh" "$AI/scripts/orchestrator-harness/worker-terminal.sh"
  write_doctor_stub "$AI/scripts/orchestrator-harness"
  # #1717: `start` PROVISIONS the record step from the harness checkout — `recorder_src()` resolves
  # `$HARNESS/../record-review.sh` plus its declared sibling `lib/diff-normalize.py` — so a fixture
  # checkout without the pair makes `start` die "the harness checkout must be a full agent-infra
  # checkout" BEFORE the probe under test ever runs (they are needed by §7's `start` and by §9's
  # `start`/`apply` arms). Carry them here, exactly where a real checkout has them, so each fixture
  # stays a CELL and not a partial copy that only the newest refusal can reach.
  printf '#!/bin/bash\nexit 0\n' > "$AI/scripts/record-review.sh"
  stub_recorder_libs "$AI/scripts"
  # …and the LANDING RAIL `start` provisions beside it (#2176). `rail_src_dir()` is `$HARNESS/..`, so
  # it reads the same `$AI/scripts/` the recorder comes from.
  stub_rail "$AI/scripts"
  # #1932: `prune` delegates a worktree `.venv` to this reaper, so the fixture checkout carries the
  # REAL script — a fixture without it would make every prune arm pass for the wrong reason ("reaper
  # not found, so nothing was removed"), which is exactly the vacuous shape this suite avoids.
  cp "$HERE/reap-lane-venvs.sh" "$AI/scripts/reap-lane-venvs.sh"
  git -C "$AI" add -A
  git -C "$AI" commit -q -m base
  git -C "$AI" branch -M main
  git -C "$AI" remote add origin "$AI_ORIGIN"
  git -C "$AI" push -q origin main
  git -C "$AI" fetch -q origin
}
# #1989: `cmd_check` now requires cloud-cell-doctor.sh, and `start` launches it as a LOOP. An empty
# fixture file would make that session exit immediately (a real tmux server notices; the doubles
# below do not), so every fixture gets a stub that stays alive for the `loop` verb. It exits 0 for
# every other verb, so it can never decide an assertion in place of the code under test.
write_doctor_stub() { # <dir>
  mkdir -p "$1" || return 1
  printf '#!/bin/bash\n[ "${1:-}" = loop ] && exec sleep 20\nexit 0\n' > "$1/cloud-cell-doctor.sh" || return 1
  chmod +x "$1/cloud-cell-doctor.sh"
}

# The LANDING RAIL (#2176). `start` provisions it into $CELL_HOME/.pi/agent/scripts/ and `cmd_check`
# certifies a cell only when the CLOSURE is present and executable — `admin-merge.sh` PLUS the three
# helpers it execs from its own directory (`ci-failure-set.sh`, `ci_exemption.py`,
# `ci-workflow-pr-evaluable.sh`), because the rail refuses to run when any is missing. So a fixture
# that stubs the rail with one file exercises the incomplete-rail refusal instead of the arm it says
# it exercises, and a fixture that stubs none of it dies there instead. This is the same rule the
# `$SEED_WORKERS`/record-step fixtures already follow: every fixture must be a CELL, not a partial
# copy that only the newest refusal can reach.
stub_rail() { # <dir>
  local _n
  mkdir -p "$1" || return 1
  for _n in $RAIL_FILES; do
    printf '#!/bin/bash\nexit 0\n' > "$1/$_n" || return 1
    chmod +x "$1/$_n" || return 1
  done
}

make_ai_repo

SUP_RC=0; SUP_OUT=''
sup() {
  SUP_OUT="$(CELL_HOME="$T/home" ENV_FILE="$T/keys.env" SESSION="ai1713-test-$$" O="$T/o" REPO="$T/not-a-repo" \
             HARNESS_REPO="$AI" HARNESS_FETCH=0 \
             bash "$SUP" "$1" 2>&1)"
  SUP_RC=$?
}

# `cmd_check` probes `git`/`python3`/`pi` on PATH (#1717), so a fixture has to satisfy that probe —
# but stubbing a tool the FIXTURE ITSELF needs SHADOWS the real one, and the probe under test then
# reads the stub instead of reality: a `git` stub makes the provenance gate's `rev-parse` return
# empty, so a healthy harness reads as unverifiable and §7/§8/§9 assert against the WRONG refusal (or
# die in `harness_apply` with "cannot pin a harness to verify against"). Stub the GAPS the host
# leaves (the ubuntu CI runner installs no `pi`), never the tools.
stub_missing() { # <bin dir> <tool>…
  local d="$1"; shift
  local t
  mkdir -p "$d"
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || { printf '#!/bin/bash\nexit 0\n' > "$d/$t"; chmod +x "$d/$t"; }
  done
}

# A temp HOME and a state dir per case, so no case can see another's O.
mkdir -p "$T/home"
# ── seed_provider_store <home> — make a FIXTURE home look like a PROVISIONED CELL (agent-infra#2024) ──
# `check` now refuses a box whose provider CREDENTIAL STORE (`<home>/.pi/agent/auth.json`) holds no
# credential for the lane provider and whose keys.env carries none to repair it from — because such a
# box cannot answer a prompt, and pi exits in ~8 s with `No API key found`, which a launch verifier
# reads as "ran". Every fixture below is meant to be a cell that PASSES some other gate, so a
# fixture without a provider credential is not "a cell with one fewer concern": it is a cell that
# would be refused before reaching the gate under test. Seeding the store is what keeps each arm's
# assertion attributable to its own subject — the same reason the fixtures seed `gh`, `pi`, the
# record step and $O's workers instead of letting an unrelated precondition decide the arm.
# (The store-gate ARMS themselves point at homes where they deliberately leave the store empty.)
seed_provider_store() {
  local home="${1%/}"
  mkdir -p "$home/.pi/agent" 2>/dev/null || return 1
  printf '{"deepseek":{"type":"api_key","key":"sk_fixture_only"}}\n' > "$home/.pi/agent/auth.json"
  chmod 600 "$home/.pi/agent/auth.json" 2>/dev/null
}
seed_provider_store "$T/home"
# Each case starts with NO doctor session for this suite's pinned name: a session left by an earlier
# case is indistinguishable by name from this one's (machine-scoped names), and the supervisor now
# refuses to bless a doctor session it cannot prove is its own (#1989) — so the leftover must be
# cleared, or a later, unrelated arm fails for a reason it is not about.
say_case() { tmux kill-session -t "=${DOCTOR_SESSION:-cell-doctor}" 2>/dev/null || true; echo; echo "── $1 ──"; }

# ── 1) keys.env with a top-level `exit` ──────────────────────────────────────────────────────────
say_case "keys.env = 'exit 0' (the measured #1713 shape)"
printf 'exit 0\n' > "$T/keys.env"

sup status
[ "$SUP_RC" -ne 0 ] && ok "status: non-zero ($SUP_RC) instead of silent 0" \
                    || bad "status: returned 0 (silent success) — output: $SUP_OUT"
case "$SUP_OUT" in
  *FATAL*keys.env*) ok "status: names keys.env in the failure" ;;
  *) bad "status: failure not explained — output: $SUP_OUT" ;;
esac

sup check
[ "$SUP_RC" -ne 0 ] && ok "check: non-zero ($SUP_RC) — it never judged the cell" \
                    || bad "check: returned 0 having judged nothing"

sup start
[ "$SUP_RC" -ne 0 ] && ok "start: non-zero ($SUP_RC) having started nothing" \
                    || bad "start: returned 0 having started nothing"
case "$SUP_OUT" in
  *"controller started"*) bad "start: CLAIMED success without a session" ;;
  *) ok "start: never claims 'controller started' on this path" ;;
esac

# ── 2) the `exec` variant of the same root (replaces the sourcing shell) ─────────────────────────
say_case "keys.env = 'exec true' (top-level exec, same root)"
printf 'exec true\n' > "$T/keys.env"
sup start
[ "$SUP_RC" -ne 0 ] && ok "start: non-zero ($SUP_RC) for a top-level exec" \
                    || bad "start: returned 0 for a top-level exec"
case "$SUP_OUT" in
  *"controller started"*) bad "start: CLAIMED success for a top-level exec" ;;
  *) ok "start: no success claim for a top-level exec" ;;
esac

# ── 3) keys.env bash cannot parse: `.` fails but does NOT end the shell, so the script used to ────
#       carry on with none of the file's variables and report healthy (a fail-open of the same class)
say_case "keys.env is not valid shell"
printf 'FOO=$(unbalanced\n' > "$T/keys.env"
sup status
[ "$SUP_RC" -ne 0 ] && ok "status: non-zero ($SUP_RC) for an unparseable keys.env" \
                    || bad "status: returned 0 for an unparseable keys.env"

# ── 4) NON-VACUITY / no false block: a normal keys.env must still work ──────────────────────────
say_case "normal keys.env (must NOT be blocked)"
printf 'O=%s/o\n' "$T" > "$T/keys.env"
sup status
[ "$SUP_RC" -eq 0 ] && ok "status: still exits 0 for a normal keys.env" \
                    || bad "status: FALSE BLOCK of a normal keys.env (rc=$SUP_RC): $SUP_OUT"
case "$SUP_OUT" in
  *"controller:"*) ok "status: reported controller state" ;;
  *) bad "status: no state reported — output: $SUP_OUT" ;;
esac
case "$SUP_OUT" in
  *FATAL*) bad "status: a FATAL fired on a normal file — output: $SUP_OUT" ;;
  *) ok "status: no guard fired on a normal file" ;;
esac
case "$SUP_OUT" in
  *"state dir: $T/o"*) ok "status: keys.env's O= reached the supervisor" ;;
  *) bad "status: keys.env assignment did not reach the supervisor — output: $SUP_OUT" ;;
esac

# A trailing command that RETURNS NON-ZERO is not an early exit: `.` returns that status but the
# file ran to the end, and `exit 0`-style detection must not treat it as a refusal.
say_case "normal keys.env whose last line fails (not an early exit)"
printf 'O=%s/o\n[ -n "" ]\n' "$T" > "$T/keys.env"
sup status
[ "$SUP_RC" -eq 0 ] && ok "status: a failing last line is not an early exit (rc=0)" \
                    || bad "status: FALSE BLOCK on a file with a failing last line (rc=$SUP_RC): $SUP_OUT"

# ── 5) `start` must never report success when a precondition fails (empty $O / no repo) ──────────
say_case "start with a normal keys.env but a failed precondition"
printf 'O=%s/o\n' "$T" > "$T/keys.env"
rm -rf "$T/o"
sup start
[ "$SUP_RC" -ne 0 ] && ok "start: non-zero ($SUP_RC) when the cell cannot run a controller" \
                    || bad "start: returned 0 with no repo and no session"
case "$SUP_OUT" in
  *"controller started"*) bad "start: CLAIMED success on a failed precondition" ;;
  *) ok "start: no success claim on a failed precondition" ;;
esac

# ── 6) the same root in cloud-cell-bringup.sh --check ────────────────────────────────────────────
# `--check`'s success line is the `CELL READY` banner reached at the END of main(); a top-level
# `exit` in keys.env ended the script before it, so rc=0 with NO banner read as readiness. The
# toolchain is stubbed so the check is hermetic (the real `pi` is not installed on the runner).
say_case "cloud-cell-bringup.sh --check with a top-level exit in keys.env"
STUB="$T/stub"; mkdir -p "$STUB"
# `gh`/`tmux`/`node`/`uv`/`pi`/`docker` MUST be stubs — the suite is offline and the real tmux server
# must never be touched — but `git`/`python3` are stubbed only on the hosts that LACK them. An `exit 0`
# `git` answers nothing, and shadowing the real one is the exact trap that cost §7/§8 two review rounds
# (see `stub_missing`): the next assertion added here would inherit a git that cannot resolve a ref.
for c in gh node uv tmux pi docker; do
  printf '#!/bin/sh\nexit 0\n' > "$STUB/$c"; chmod +x "$STUB/$c"
done
stub_missing "$STUB" git python3
printf '#!/bin/sh\nprintf 200\n' > "$STUB/curl"   # check_network reads %{http_code} on stdout
chmod +x "$STUB/curl"
mkdir -p "$T/bringup-home"
BR_OUT=''; BR_RC=0
# ⛔ GH_TOKEN_FILE is pinned into the temp dir: cloud-cell-bringup.sh now bounds the pushed token
# file's lifetime with an EXIT trap (agent-infra#1718), so leaving it at its default would make THIS
# suite delete the real /tmp/.gh-tok on the machine it runs on — hermetic means hermetic.
bringup() {
  BR_OUT="$(PATH="$STUB:$PATH" CELL_HOME="$T/bringup-home" ENV_FILE="$T/keys.env" GH_TOKEN_FILE="$T/gh-tok" \
            bash "$BRINGUP" --check 2>&1)"
  BR_RC=$?
}

printf 'exit 0\n' > "$T/keys.env"
bringup
[ "$BR_RC" -ne 0 ] && ok "bringup --check: non-zero ($BR_RC) instead of a silent 0" \
                   || bad "bringup --check: returned 0 without reaching CELL READY"
case "$BR_OUT" in
  *"CELL READY"*) bad "bringup --check: printed CELL READY for a keys.env that exits" ;;
  *) ok "bringup --check: no CELL READY claim" ;;
esac
case "$BR_OUT" in
  *"ok: sourced"*) bad "bringup --check: claimed the file was sourced" ;;
  *) ok "bringup --check: does not claim the file was sourced" ;;
esac

# NON-VACUITY: the same harness with a normal keys.env must get PAST the source (it may still fail
# later — the provider probe is not stubbed — but the sourcing guard must not be what stops it).
printf 'DEEPSEEK_API_KEY=x\n' > "$T/keys.env"
bringup
case "$BR_OUT" in
  *"ok: sourced"*) ok "bringup --check: a normal keys.env IS sourced (guard does not over-block)" ;;
  *) bad "bringup --check: FALSE BLOCK of a normal keys.env — output: $BR_OUT" ;;
esac
case "$BR_OUT" in
  *"did not finish sourcing"*) bad "bringup --check: the completion guard fired on a normal file" ;;
  *) ok "bringup --check: the completion guard did not fire on a normal file" ;;
esac

# ── 7) the SECOND tmux boundary: the key must reach the MERGE WORKERS (agent-infra#1711) ─────────
# `start` re-sources $ENV_FILE into the CONTROLLER's shell, but orch-loop.sh spawns each merge
# worker through a SECOND `tmux new-session`. A session is served from the SERVER's environment plus
# the names in tmux's `update-environment` (which tmux copies out of the CREATING CLIENT's
# environment), so on a PRE-EXISTING server the worker got neither the key nor the cell's HOME:
# record-review.sh found no $AI_REVIEW_GATE_KEY and no $HOME/.pi/agent/.ai-review-gate-key, posted an
# UNSIGNED marker, and the required ai-review-gate check went red — while this preflight printed ok.
#
# The scenario below IS the failing one the issue names: the tmux server is created FIRST, by an
# operator session carrying the operator's HOME and no key (a server that survived `stop`, an
# operator's own session on the VM, or a key rotated into keys.env after the server came up). It
# drives the SHIPPED `start`, then a controller that spawns a worker exactly as orch-loop.sh does
# (`tmux new-session -d -s merge-1 …`), through a tmux double that models that one rule and nothing
# else. The same scenario is re-run against a REAL tmux when one is installed (the delivery rule was
# confirmed empirically on tmux 3.4 — the cloud cell's version — and 3.8); ubuntu-latest ships no
# tmux, so the double is what keeps the assertion running on the runner.
#
# The COLD variant (no server at all) runs too: there, `show-options`/`set-option` cannot reach a
# server and FAIL (measured — they do not start one), so a publish that is not guarded by a
# server-existence probe makes `start` die on every cold cell, which is the common path.
say_case "the merge key reaches a WORKER across the second tmux boundary"

W="$T/wk"; mkdir -p "$W/cellhome/.pi/agent" "$W/otherhome" "$W/bin" "$W/stub" "$W/realbin"
ai_init_repo "$W/repo"
ai_worktree "$W/harness"
# Mirror the shipped required-worker set (`cloud-cell-supervisor.sh` cmd_check): claims.sh is a
# required worker script now (orch-loop.sh/merge-one.sh SOURCE it from $O), so a fixture without it
# dies in cmd_check with "worker scripts missing from …: claims.sh".
seed_site "$LINENO"; for f in $SEED_WORKERS; do : > "$W/harness/$f"; done
write_doctor_stub "$W/harness"
printf '#!/bin/bash\nexit 0\n' > "$W/bin/gh"; chmod +x "$W/bin/gh"
# #1717: the shipped `start` PROVISIONS the record step from the checkout, and `cmd_check` refuses a
# cell without it — or without its declared sibling `lib/diff-normalize.py` (the recorder resolves the
# normalizer as its OWN sibling). So the fixture must carry the PAIR one directory up from the
# harness, exactly where recorder_src()/recorder_lib_src() look, or every §7 case dies before the
# session launch. The `pi` stub is the new runtime-dependency probe: the ubuntu CI runner installs
# none, so a fixture that leans on the host PATH reddens on the runner only (#1348/#1369 class).
# ⛔ GAPS ONLY (see `stub_missing`): `git` must stay REAL, because the provenance gate's `rev-parse`
# and `harness_apply`'s ref resolution READ its output — an `exit 0` stub prints nothing, so a
# healthy fixture harness reads as UNVERIFIABLE and every §7 `start` dies "cannot resolve origin/main
# … cannot pin a harness to verify against" instead of exercising key delivery.
printf '#!/bin/bash\nexit 0\n' > "$W/record-review.sh"; chmod +x "$W/record-review.sh"
stub_recorder_libs "$W"   # #4105: every DECLARED sibling, not just the normalizer
stub_rail "$W"   # #2176: the rail `start` provisions beside the recorder, one above the harness
stub_missing "$W/bin" pi
# The controller's ONLY relevant act: the second tmux boundary. `sleep 4` keeps the session alive
# past cmd_start's own `sleep 3` has-session check.
cat > "$W/harness/orch-loop.sh" <<EOF
#!/bin/bash
tmux new-session -d -s merge-1 "bash '$W/harness/merge-one.sh'"
sleep 4
EOF
# record-review.sh's own key resolution, verbatim: env first, else the key file under \$HOME.
cat > "$W/harness/merge-one.sh" <<EOF
#!/bin/bash
k="\${AI_REVIEW_GATE_KEY:-}"
if [ -z "\$k" ] && [ -f "\$HOME/.pi/agent/.ai-review-gate-key" ]; then k="\$(cat "\$HOME/.pi/agent/.ai-review-gate-key")"; fi
printf '%s' "\${DEEPSEEK_API_KEY:-}" > '$W/worker-prov'
printf 'HOME=%s\\nO=%s\\nO_WORK=%s\\n' "\${HOME:-}" "\${O:-}" "\${O_WORK:-}" > '$W/worker-env'
printf '%s' "\$k" | tr -d '[:space:]' > '$W/worker-key'
EOF
chmod +x "$W/harness/orch-loop.sh" "$W/harness/merge-one.sh"
# ⛔ COMMIT the fixture harness. The provenance gate now REFUSES a dirty harness tree (§9's dirty
# arm), and this fixture writes its worker scripts into the worktree AFTER `worktree add` — left
# untracked, every §7 `start` would refuse for the DIRTY reason instead of exercising key delivery.
# HARNESS_REF is pinned to this commit so the relation the gate sees is still `current`.
git -C "$W/harness" add -A
git -C "$W/harness" commit -q -m "section 7 fixture harness"
W_REF="$(git -C "$W/harness" rev-parse HEAD)"

# A tmux double for the rules under test. The first `new-session` starts the SERVER, which inherits
# ITS client's environment — including the operator's HOME and whatever key it did or did not have;
# that snapshot IS the pre-existing server the defect lives on. Each subsequent `new-session` builds
# the session environment from the server snapshot plus the `update-environment` names taken from the
# CREATING CLIENT (a name absent from the client is REMOVED), and runs the session command with it.
# ⛔ `show-options`/`set-option` FAIL when no server exists — they do not start one (measured on
# tmux 3.8). Without that, the cold case below would model a server that is not there, and the
# regression that broke it would stay invisible. Every argv is recorded, so "the secret never reaches
# a tmux command line" is asserted over ALL tmux calls, not just the session command.
cat > "$W/stub/tmux" <<'STUB'
#!/bin/bash
S="${AI1711_STATE:?}"
printf '%s\n' "$*" >> "$S/argv"
no_server() { [ ! -f "$S/server-env" ]; }
sub="${1:-}"; shift
case "$sub" in
  has-session)
    n=""; while [ $# -gt 0 ]; do case "$1" in -t) n="$2"; shift 2 ;; *) shift ;; esac; done
    # tmux's `-t =name` means EXACT match; every other form is a prefix. The double must model that,
    # or a `has-session -t "=cell-doctor"` would look for a session LITERALLY named `=cell-doctor`.
    n="${n#=}"
    no_server && exit 1
    [ -n "$n" ] && [ -f "$S/up.$n" ] && exit 0; exit 1 ;;
  show-options)
    no_server && exit 1
    # Only `update-environment` is modelled, and the option NAME is matched — a typo'd option would
    # otherwise be invisible on a tmux-less runner.
    [ "${1:-}" = "-gqv" ] && shift
    [ "${1:-}" = "update-environment" ] || exit 1
    cat "$S/update-env" 2>/dev/null; exit 0 ;;
  set-option)
    no_server && exit 1
    [ "${1:-}" = "-g" ] && shift
    [ "${1:-}" = "update-environment" ] || exit 1
    shift
    printf '%s' "${1:-}" | tr ' ' '\n' | grep . > "$S/update-env" || true
    exit 0 ;;
  new-session)
    if no_server; then
      # ⛔ `O_WORK` IS IN THE SNAPSHOT BECAUSE A REAL SERVER INHERITS THE CLIENT'S WHOLE ENVIRONMENT
      # (#2095): the list below is a deterministic SLICE of that environment, and the cold arms assert
      # that a worker created with no pre-existing server still receives the harness root. Omit it here
      # and the double models a tmux that drops an exported variable — the opposite of the real one.
      for v in PATH HOME O O_WORK AI_REVIEW_GATE_KEY DEEPSEEK_API_KEY AI1711_STATE; do
        declare -p "$v" 2>/dev/null || printf 'unset %s\n' "$v"
      done > "$S/server-env"
      # Seed a representative slice of tmux's own compiled-in default list, so the suite can tell an
      # APPEND from a REPLACEMENT — without it, `set-option` overwriting the list is invisible.
      printf 'DISPLAY\nSSH_AUTH_SOCK\n' > "$S/update-env"
    fi
    sess=""; cmd=""
    while [ $# -gt 0 ]; do case "$1" in
      -d) shift ;; -s) sess="$2"; shift 2 ;; -c) shift 2 ;; *) cmd="$1"; shift ;; esac; done
    : > "$S/up.$sess"
    printf '%s\n' "$cmd" > "$S/cmd.$sess"
    {
      cat "$S/server-env"
      if [ -f "$S/update-env" ]; then
        while IFS= read -r n; do
          [ -n "$n" ] || continue
          declare -p "$n" 2>/dev/null || printf 'unset %s\n' "$n"
        done < "$S/update-env"
      fi
    } > "$S/env.$sess"
    ( env -i /bin/bash -c '. "$1"; eval "$2"' _ "$S/env.$sess" "$cmd" >/dev/null 2>&1 & )
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$W/stub/tmux"

# A real tmux is optional: this suite must run on a runner that ships none (ubuntu-latest). Where
# one exists the SAME scenario is re-run for real, through a shim that pins a private socket and
# skips the user's tmux.conf, so the assertion is never only the double's opinion.
REAL_TMUX="$(command -v tmux || true)"
if [ -n "$REAL_TMUX" ]; then
  cat > "$W/realbin/tmux" <<EOF
#!/bin/bash
exec "$REAL_TMUX" -L "\${AI1711_SOCK:?}" -f /dev/null "\$@"
EOF
  chmod +x "$W/realbin/tmux"
else
  echo "  ⏭ SKIP: no tmux on this host — §7 asserts against the double only"
fi

K_ENV="KEY-ENV-$$"; K_FILE="KEY-FILE-$$"; K_AMB="KEY-AMBIENT-$$"; K_PROV="KEY-PROV-$$"
printf 'AI_REVIEW_GATE_KEY=%s\nDEEPSEEK_API_KEY=%s\n' "$K_ENV" "$K_PROV" > "$W/keys-env.env"
printf '# deliberately carries no merge key\nDEEPSEEK_API_KEY=%s\n' "$K_PROV" > "$W/keys-file.env"
printf '%s\n' "$K_FILE" > "$W/cellhome/.pi/agent/.ai-review-gate-key"

# wk_case <kind:stub|real> <route:env|file|amb> <server:pre|cold>
#   pre  — an OPERATOR server already exists (the scenario the issue names: it supplies the session
#          environment, so without publication the worker gets the operator's HOME and no key)
#   cold — no server at all; `start` CREATES one, and it inherits the supervisor's own environment
#   route=env  keys.env carries the key;              want $K_ENV
#   route=file keys.env carries none, the key FILE does; want $K_FILE
#   route=amb  as `file`, PLUS a stale AI_REVIEW_GATE_KEY exported into the supervisor's own shell.
#              The worker must still resolve the FILE: `record-review.sh` is env-FIRST, so an ambient
#              export that reaches the session SHADOWS the authoritative file and signs reviews with
#              the wrong value while the preflight printed ok.
wk_case() {
  local kind="$1" route="$2" server="$3" bin st="" sock="" envf sess rc=0 i got want tag amb=""
  tag="$kind/$route/$server"
  bin="$W/$([ "$kind" = real ] && echo realbin || echo stub)"
  rm -f "$W/worker-key" "$W/worker-env" "$W/worker-prov"
  if [ "$kind" = real ]; then
    sock="ai1711-$$-$route-$server"; AI1711_SOCKS="$AI1711_SOCKS $sock"
    if [ "$server" = pre ]; then
      env -i PATH="$bin:$PATH" HOME="$W/otherhome" AI1711_SOCK="$sock" "$bin/tmux" \
        new-session -d -s operator "sleep 600" >/dev/null 2>&1 || true
    fi
  else
    st="$W/state.$route.$server"; rm -rf "$st"; mkdir -p "$st"
    if [ "$server" = pre ]; then
      env -i PATH="$bin:$PATH" HOME="$W/otherhome" AI1711_STATE="$st" "$bin/tmux" \
        new-session -d -s operator "true" >/dev/null 2>&1 || true
      [ -s "$st/server-env" ] || bad "$tag: fixture broken — the pre-existing server was not created"
    fi
  fi
  # `env` uses the same file for both file-backed routes; `amb` adds the stale export.
  envf="$W/keys-$route.env"
  if [ "$route" = env ]; then
    want="$K_ENV"; envf="$W/keys-env.env"
  else
    want="$K_FILE"; envf="$W/keys-file.env"
  fi
  [ "$route" = amb ] && amb="$K_AMB"
  sess="ai1711-$kind-$route-$server"
  # agent-infra#1761: `start` now reads the CONTROLLER (the lock holder and this cell's own
  # orch-loop.sh processes), not just the tmux session, and refuses when one is already live. The
  # fixture's controller is a 4s stub that the tmux double leaves running after the arm's assertion
  # completes, so without reaping it the NEXT arm's `start` (correctly) refuses and every later arm
  # reddens for a fixture reason rather than the key-delivery rule it means to test.
  pkill -f "$W/harness/orch-loop\.sh" 2>/dev/null || true
  for i in $(seq 1 40); do pgrep -f "$W/harness/orch-loop\.sh" >/dev/null 2>&1 || break; sleep 0.25; done
  env AI_REVIEW_GATE_KEY="$amb" PATH="$W/bin:$bin:$PATH" AI1711_STATE="$st" AI1711_SOCK="$sock" \
      CELL_HOME="$W/cellhome" HOME="$W/cellhome" ENV_FILE="$envf" \
      SESSION="$sess" DOCTOR_SESSION="cell-doctor-1711" O="$W/o" O_WORK="$W/o-work" REPO="$W/repo" HARNESS="$W/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 SCOPE=own MIN_FREE_MB=1 \
      HARNESS_REF="$W_REF" \
      bash "$SUP" start >"$W/start.$kind.$route.$server.out" 2>&1 || rc=$?
  for i in $(seq 1 80); do [ -f "$W/worker-key" ] && break; sleep 0.25; done
  if [ "$rc" -ne 0 ]; then
    bad "$tag: start failed (rc=$rc): $(tail -2 "$W/start.$kind.$route.$server.out" | tr '\n' ' ')"
    return
  fi
  # #2176 — THE LANDING RAIL. Step 4 (the recorder, provisioned above by the shipped `start`) is
  # only half the landing contract; step 5 is `admin-merge.sh`. A cell that receives the recorder and
  # not the rail completes a PAID review, mints a clean record, and then has nothing runnable — the
  # state agent-infra#2176 measured on every Linux cell, reached here because `start` provisioned the
  # recorder only. Asserted as the CLOSURE the rail actually execs, and ONCE: the delivery is
  # idempotent and this function runs per route/server combination.
  if [ "${RAIL_ASSERTED:-0}" = 0 ]; then
    RAIL_ASSERTED=1
    for _rf in $RAIL_FILES; do
      [ -f "$W/cellhome/.pi/agent/scripts/$_rf" ] && [ -x "$W/cellhome/.pi/agent/scripts/$_rf" ] \
        && ok "start: provisioned landing-rail file $_rf into \$CELL_HOME/.pi/agent/scripts/ (#2176)" \
        || bad "start: did NOT provision $_rf — a cell holding only the recorder can review, record and then NEVER LAND (#2176)"
    done
    grep -q "provisioned landing rail: $W/harness/../admin-merge.sh -> $W/cellhome/.pi/agent/scripts/admin-merge.sh" \
        "$W/start.$kind.$route.$server.out" \
      && ok "start: says WHICH tree the rail came from (a wrong checkout is visible, not silent)" \
      || bad "start: never reported provisioning the rail — $(grep -i 'rail' "$W/start.$kind.$route.$server.out" | head -2 | tr '\n' ' ')"
  fi
  got="$(cat "$W/worker-key" 2>/dev/null || true)"
  [ "$got" = "$want" ] \
    && ok "$tag: the WORKER resolved the merge key across the second tmux boundary" \
    || bad "$tag: the worker got '${got:-<none>}' (want $want) — the delivery did not cross; start said: $(grep -i 'key\|FATAL' "$W/start.$kind.$route.$server.out" | head -2 | tr '\n' ' ')"
  [ "$route" = amb ] && { [ "$got" != "$K_AMB" ] \
    && ok "$tag: a stale ambient export did NOT shadow the authoritative key FILE" \
    || bad "$tag: the worker signed with the AMBIENT export ($K_AMB) instead of the key file"; }
  grep -q "^HOME=$W/cellhome$" "$W/worker-env" 2>/dev/null \
    && ok "$tag: the worker's \$HOME is \$CELL_HOME (so the key FILE resolves too)" \
    || bad "$tag: worker HOME was not \$CELL_HOME — $(tr '\n' ' ' < "$W/worker-env" 2>/dev/null)"
  # $O is the second half of the same root: a worker that defaults $HOME/orchestrator writes state
  # the controller never reads. Asserted, or dropping it from WORKER_ENV_NAMES stays green.
  grep -q "^O=$W/o$" "$W/worker-env" 2>/dev/null \
    && ok "$tag: the worker's \$O is the controller's (no split state dir)" \
    || bad "$tag: worker \$O was not $W/o — $(tr '\n' ' ' < "$W/worker-env" 2>/dev/null)"
  # ⛔ AND THE HARNESS ROOT IS A DIFFERENT NAME (#2095, review of #3846 P1). `O` is the STATE dir, so a
  # worker that crosses this boundary without `O_WORK` resolves its modules (`claims.sh`,
  # `merge-one.sh`) from a directory that holds none of them and loses the landing/head claims
  # SILENTLY. Asserted here rather than only in worker-terminal's own suite because THIS is the second
  # tmux boundary: the `pre` arms are the ones that redden if `O_WORK` is dropped from
  # WORKER_ENV_NAMES (an operator's existing server supplies the session env).
  grep -q "^O_WORK=$W/o-work$" "$W/worker-env" 2>/dev/null \
    && ok "$tag: the worker's \$O_WORK is the controller's harness root (its module layer resolves)" \
    || bad "$tag: worker \$O_WORK was '$(sed -n 's/^O_WORK=//p' "$W/worker-env" 2>/dev/null)' (want $W/o-work) — a dropped work root silently loses the merge claims"
  # agent-infra#1852: the provider runtime credential is the second half of the same delivery. A cell
  # whose WORKER_ENV_NAMES omits DEEPSEEK_API_KEY still MERGES (the rail needs no agent) while EVERY
  # review and fixer dies `No API key found for deepseek`, so merge-<PR> ends verdict:<none> forever
  # and the cell reports RUNNING. ⛔ This is the assertion a reverted WORKER_ENV_NAMES reddens on the
  # pre-existing-server arms: the operator's server holds no provider value, so only publication can
  # carry it across the second tmux boundary.
  gotp="$(cat "$W/worker-prov" 2>/dev/null || true)"
  [ "$gotp" = "$K_PROV" ] \
    && ok "$tag: the WORKER received DEEPSEEK_API_KEY (the runtime credential)" \
    || bad "$tag: the worker's DEEPSEEK_API_KEY was '${gotp:-<none>}' (want $K_PROV) — a dropped provider name leaves every review/fixer dead 'No API key found for deepseek' while the cell reports RUNNING"
  # The NAMES are published (the mechanism) — but ONLY when there was a server to publish into. A
  # cold start must not lose the option, and must not die trying: the server it creates inherits the
  # same names from this shell (the delivery assertion above is what proves that).
  if [ "$kind" = stub ]; then
    if [ "$server" = pre ]; then
      grep -qx 'AI_REVIEW_GATE_KEY' "$st/update-env" 2>/dev/null \
        && ok "$tag: start published AI_REVIEW_GATE_KEY into tmux update-environment" \
        || bad "$tag: update-environment does not carry the key name"
      # APPEND, not REPLACE: the double seeds DISPLAY + SSH_AUTH_SOCK when the server starts.
      if grep -qx 'DISPLAY' "$st/update-env" 2>/dev/null && grep -qx 'SSH_AUTH_SOCK' "$st/update-env" 2>/dev/null; then
        ok "$tag: the publish APPENDED (the server's own default names survived)"
      else
        bad "$tag: the publish REPLACED update-environment — the server's default names were dropped"
      fi
    else
      if grep -qx 'AI_REVIEW_GATE_KEY' "$st/update-env" 2>/dev/null; then
        bad "$tag: a cold start published into a server that was not there"
      else
        ok "$tag: cold start did not publish (the server it creates carries the names already)"
      fi
    fi
  fi
  # The secret VALUE must never reach a tmux command line. Over EVERY argv the double saw (the
  # session command, `set-option`, `set-environment`, anything) where the double exists, and over
  # the operator-visible output everywhere — labelled separately, because the real half inspects no
  # argv and must not print a claim about one.
  if [ "$kind" = stub ]; then
    if grep -qF "$K_ENV" "$st/argv" 2>/dev/null || grep -qF "$K_AMB" "$st/argv" 2>/dev/null \
       || grep -qF "$K_PROV" "$st/argv" 2>/dev/null; then
      bad "$tag: the secret VALUE reached a tmux argv"
    else
      ok "$tag: the secret VALUE is on no tmux argv (every call the double saw)"
    fi
  fi
  if grep -qF "$K_ENV" "$W/start.$kind.$route.$server.out" 2>/dev/null \
     || grep -qF "$K_AMB" "$W/start.$kind.$route.$server.out" 2>/dev/null \
     || grep -qF "$K_PROV" "$W/start.$kind.$route.$server.out" 2>/dev/null; then
    bad "$tag: the secret VALUE reached operator-visible output"
  else
    ok "$tag: the secret VALUE is not in the operator-visible output"
  fi
}

wk_case stub env pre
wk_case stub file pre
wk_case stub amb pre
wk_case stub env cold
wk_case stub file cold
wk_case stub amb cold
if [ -n "$REAL_TMUX" ]; then
  wk_case real env pre
  wk_case real file pre
  wk_case real amb pre
  wk_case real env cold
  wk_case real file cold
  wk_case real amb cold
fi

# ── 8) the check gate refuses a repo that cannot provision DISPATCH (agent-infra#1736) ───────────
# `refresh-candidates.sh` is the step that refills the dispatch backlog, and orch-loop.sh runs it in
# a BACKGROUNDED subshell — so a refresh that aborts every cycle cannot fail the loop: the controller
# reports RUNNING with `lanes: 0` forever and the cell is MERGE-ONLY (measured 2026-10-14 on the
# first cmux cloud cell, pointed at agent-infra). `check` is the gate `start` runs before the
# controller exists, so it must REFUSE such a repo — with the reason — rather than leave the failure
# to be discovered as silence. These cases drive the SHIPPED supervisor against a stub probe.
say_case "the check gate refuses a repo that cannot provision dispatch (#1736)"
F="$T/cellcheck"; mkdir -p "$F/home" "$F/o" "$F/bin"
# A PROVISIONED CELL, which is what every arm below claims to be testing: `check` refuses a box
# with no usable stored credential and nothing in keys.env, so an unseeded fixture would decide
# each arm with that refusal instead of its own subject (the store-gate ARMS unseed it again).
seed_provider_store "$F/home"
ai_init_repo "$F/repo"
ai_worktree "$F/harness"
# Mirror the shipped required-worker set (`cloud-cell-supervisor.sh` cmd_check): claims.sh is a
# required worker script now, so a fixture without it dies in cmd_check with "worker scripts
# missing from …: claims.sh" before the #1736 provisioning contract below can be exercised.
# (P1, 2026-10-14 review round — the §7 fixture was updated, this one was missed.)
seed_site "$LINENO"; for f in $SEED_WORKERS; do
  : > "$F/harness/$f"; : > "$F/o/$f"
done
write_doctor_stub "$F/harness"; write_doctor_stub "$F/o"
printf '#!/bin/bash\nexit 0\n' > "$F/bin/gh"; chmod +x "$F/bin/gh"
# #1717: cmd_check now also refuses a cell without the record step (and its declared sibling), so a
# dispatch-provisioning fixture must be a cell that PASSES that earlier probe — otherwise every
# assertion below is decided by the recorder refusal, not by the probe under test. Same treatment
# as §7: the pair (one directory up from the harness AND in the cell's HOME), plus the
# `pi`/`git`/`python3` runtime stubs the CI runner does not install.
stub_recorder_libs "$F/home/.pi/agent/scripts"   # also creates .../scripts/, so it precedes the recorder
printf '#!/bin/bash\nexit 0\n' > "$F/home/.pi/agent/scripts/record-review.sh"
chmod +x "$F/home/.pi/agent/scripts/record-review.sh"
printf '#!/bin/bash\nexit 0\n' > "$F/record-review.sh"; chmod +x "$F/record-review.sh"
stub_recorder_libs "$F"
stub_rail "$F"; stub_rail "$F/home/.pi/agent/scripts"   # #2176: rail source + already-provisioned cell
stub_missing "$F/bin" pi
# Stand-in for refresh-candidates.sh --check: echoes the REPO/O it was handed (so a probe run
# against the wrong repo cannot pass silently) and exits with $PROBE_RC.
cat > "$F/harness/refresh-candidates.sh" <<'SH'
#!/bin/bash
echo "[refresh] check: stub probe REPO=${REPO:-} O=${O:-}"
exit "${PROBE_RC:-0}"
SH
cp "$F/harness/refresh-candidates.sh" "$F/o/refresh-candidates.sh"
chmod +x "$F/harness/refresh-candidates.sh" "$F/o/refresh-candidates.sh"
# Commit the fixture harness (see §7): the gate refuses a dirty tree, and leaving these untracked
# would make every §8 `check` refuse for the DIRTY reason rather than exercise provisioning.
git -C "$F/harness" add -A
git -C "$F/harness" commit -q -m "section 8 fixture harness"
CC_REF="$(git -C "$F/harness" rev-parse HEAD)"
CC_OUT=''; CC_RC=0
# ⛔ EVERY `check` INVOCATION IN THIS FILE NEUTRALISES THE DISK TERMS, INCLUDING THE ONES THAT ARE
# NOT ABOUT THE DISK (fresh review round 8, P1). `check` now refuses a cell that cannot fit ONE lane,
# and the binding bound is the pre-start seam's ~8 GB — so on a runner with less than that free, an
# arm like ":1641 a linked-worktree REPO is accepted" would report its `ok` by falling THROUGH a disk
# refusal it never looked at (it asserts only the absence of "no git repo at"). That is a host-decided
# success, the exact shape `disk-admission.test.sh`'s §J census forbids: `MIN_FREE_MB=500` keeps the
# shipped floor (the arms below still assert the floor where they mean to), and the three lane terms
# set to an EXPLICIT 0 (which the shipped gate honours) take the lane-fit arm out of every arm whose
# subject is something else. §(h2)/§(h3) opt back in through `prov()`.
cellcheck() {
  # $1 = PROBE_RC, $2 = TORTOISE_REPO to make AMBIENT in the supervisor's own shell ('' = none).
  # `TORTOISE=` is cleared so the alias cannot make an unforeseen case look like the one under test.
  CC_OUT="$(PROBE_RC="$1" TORTOISE_REPO="${2:-}" TORTOISE= CELL_HOME="$F/home" ENV_FILE="$F/keys.env" SESSION="ai1736-check-$$" \
            O="$F/o" REPO="$F/repo" HARNESS="$F/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$CC_REF" PATH="$F/bin:$PATH" \
            MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 bash "$SUP" check 2>&1)"
  CC_RC=$?
}
cellcheck 3
[ "$CC_RC" -ne 0 ] && ok "check: NOT PROVISIONABLE (rc=3) refuses the cell (non-zero)" \
                   || bad "check: returned 0 for a repo that cannot provision dispatch"
case "$CC_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) bad "check: still printed the CELL CAN RUN banner" ;;
  *) ok "check: no CELL CAN RUN banner on a merge-only repo" ;;
esac
case "$CC_OUT" in
  *"cannot be provisioned for dispatch"*) ok "check: names the reason (merge-only, agent-infra#1736)" ;;
  *) bad "check: the refusal does not name dispatch provisioning — output: $CC_OUT" ;;
esac
[ "$CC_RC" -ne 0 ] && case "$CC_OUT" in *"REPO=$F/repo"*) ok "check: the probe was handed the TARGET repo (not a default)";; *) bad "check: probe saw the wrong repo — $CC_OUT";; esac
cellcheck 1
[ "$CC_RC" -ne 0 ] && ok "check: a TRANSIENT probe failure (rc=1) also refuses (it is not usable now)" \
                   || bad "check: accepted a repo whose probe failed transiently"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check: a provisionable repo still passes (no false block)" \
                   || bad "check: FALSE BLOCK — rc=$CC_RC: $CC_OUT"
case "$CC_OUT" in
  *"dispatch provisioning"*) ok "check: reports the dispatch-provisioning verdict" ;;
  *) bad "check: no dispatch-provisioning verdict — output: $CC_OUT" ;;
esac
case "$CC_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) ok "check: reaches the CELL CAN RUN banner when the repo is fine" ;;
  *) bad "check: did not reach the banner on a healthy repo — output: $CC_OUT" ;;
esac

# ── THE LANDING RAIL (#2176) ────────────────────────────────────────────────────────────────────
# Step 4 of the landing contract is `record-review.sh`; step 5 is the RAIL, `admin-merge.sh`. The
# recorder is provisioned and refused above (a cell without it can never mint a record); the rail is
# the same hard dependency one step later, and certifying a cell that holds the recorder but not the
# rail is the false PASS this issue measured — the lane reviews, records, and then has nothing
# runnable. Judged as the CLOSURE the rail execs from its OWN directory, because `admin-merge.sh`
# refuses to run when any helper is missing: "the file exists" is not "the rail can run".
say_case "check certifies the landing rail only when it can actually RUN (#2176)"
cellcheck 0
case "$CC_OUT" in
  *"the LANDING RAIL is incomplete"*) bad "check: refused a cell carrying the whole rail — output: $CC_OUT" ;;
  *) ok "check: a cell carrying the full rail closure is not refused" ;;
esac
case "$CC_OUT" in
  *"landing rail present and executable"*) ok "check: reports the rail it verified (a positive reading, not an absence)" ;;
  *) bad "check: never reported the rail — output: $CC_OUT" ;;
esac
# (a) ONE helper short: the rail still EXISTS and is executable, and would exit 1 on EVERY run.
# Renaming (not deleting) keeps the mutation reversible and keeps `admin-merge.sh` present, so the
# arm cannot pass by taking a "no rail at all" path.
mv -f "$F/home/.pi/agent/scripts/ci_exemption.py" "$F/home/.pi/agent/scripts/ci_exemption.py.off"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check: a rail missing one helper it EXECS is refused (non-zero)" \
                   || bad "check: certified a cell whose admin-merge.sh would exit 1 on every run"
case "$CC_OUT" in
  *"ci_exemption.py"*) ok "check: names the missing rail file" ;;
  *) bad "check: the refusal does not name ci_exemption.py — output: $CC_OUT" ;;
esac
case "$CC_OUT" in
  *"agent-infra#2176"*) ok "check: the refusal carries its issue, so the remedy is findable" ;;
  *) bad "check: the refusal does not cite agent-infra#2176" ;;
esac
# ⛔ THE REMEDY MUST BE PASTEABLE (measured, P3): `rail_names()` prints ONE NAME PER LINE, and the
# refusal used to interpolate it straight into `for f in $(rail_names); do …`, so the command an
# operator is handed spanned FOUR lines — pasting it runs `for f in admin-merge.sh` and then
# `ci-failure-set.sh` as a command (`syntax error near unexpected token`). A refusal whose own remedy
# does not run is the same class as the false PASS this block exists to remove, and it is invisible to
# every arm above (they grep the message for NAMES, not for the SHAPE of the command in it).
# The expected list is DERIVED from `$RAIL_FILES` (one line, source order) rather than hand-copied, so a
# new rail file reaches this arm the same way it reaches every fixture — the rule at the top of this file.
case "$CC_OUT" in
  *"for f in $RAIL_FILES"*) ok "check: the rail remedy's loop list is on ONE line, so the suggested command is pasteable" ;;
  *) bad "check: the rail remedy is NOT pasteable — its for-f-in list is newline-separated — output: $CC_OUT" ;;
esac
mv -f "$F/home/.pi/agent/scripts/ci_exemption.py.off" "$F/home/.pi/agent/scripts/ci_exemption.py"
# (b) Present but NOT executable. The lane TYPES this path, so an x-less copy is a seam nobody can
# run — and it must not be certifiable, or the failure surfaces at step 5 instead of at the gate.
chmod -x "$F/home/.pi/agent/scripts/admin-merge.sh"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check: a non-executable admin-merge.sh is refused (the lane types this path)" \
                   || bad "check: certified a cell whose rail is not executable"
case "$CC_OUT" in
  *"admin-merge.sh"*) ok "check: names the non-executable rail file" ;;
  *) bad "check: the refusal does not name admin-merge.sh — output: $CC_OUT" ;;
esac
chmod +x "$F/home/.pi/agent/scripts/admin-merge.sh"
# (c) The fixture is WHOLE again — asserted, so neither mutation above can leave a later section
# reddening for a reason this one created.
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check: the restored fixture passes again (the two mutations were the only delta)" \
                   || bad "check: fixture not restored — rc=$CC_RC: $CC_OUT"

# ── the provider CREDENTIAL STORE (agent-infra#2024) ───────────────────────────────────────────
# MEASURED 2026-11-05 on all five cells: `~/.pi/agent/auth.json` was `{}` (2 bytes). pi consults the
# STORE before the environment, so a box with no stored credential and no `keys.env` key exits in ~8 s
# with `No API key found for deepseek` — a ~300-byte log and no process, which a launch verifier reads
# as "ran" (seven lanes on one box were all recorded as launched and all dead, while the controller
# reported RUNNING). `check` is the last gate before `start`, so a green banner over such a box is the
# false PASS this file refuses everywhere else. The predicate is EXACTLY "empty AND nothing in
# keys.env can repair it": a key `$ENV_FILE` carries IS delivered (a lane sources that file itself),
# so refusing that case would be a false block — it is REPORTED instead, naming the bring-up that
# makes it durable.
say_case "check refuses a box that cannot answer a prompt (empty provider store, agent-infra#2024)"
AUTH="$F/home/.pi/agent/auth.json"
say_case "check reads the Codex OAuth store for native Codex lanes (#5187)"
CODEX_AUTH="$F/home/.codex/auth.json"
mkdir -p "$(dirname "$CODEX_AUTH")"
cat > "$F/bin/codex" <<'SH'
#!/usr/bin/env bash
[[ "$*" == 'login status' && "$CODEX_HOME" == "${CODEX_FIXTURE_HOME:-$HOME/.codex}" ]] || exit 2
case "${CODEX_FIXTURE_STATUS:-chatgpt}" in
  chatgpt) printf 'Logged in using ChatGPT\n' >&2 ;;
  api-key) printf 'API key configured\n' >&2 ;;
  rejected) printf 'Logged in using ChatGPT\n' >&2; exit 1 ;;
esac
SH
chmod +x "$F/bin/codex"
printf 'PI_LANE_PROVIDER=codex\nPI_LANE_MODEL=gpt-6.2-sol\n' > "$F/keys.env"
printf '%s\n' '{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"id_token":"header.e30.signature","access_token":"fixture-access","refresh_token":"fixture-refresh"},"last_refresh":"2026-01-01T00:00:00Z"}' > "$CODEX_AUTH"
CODEX_BIN="$F/bin/codex" cellcheck 0
if [ "$CC_RC" -eq 0 ] && [[ "$CC_OUT" == *"Codex reports a ChatGPT login"* && "$CC_OUT" == *"Codex model catalog"* && "$CC_OUT" != *"fixture-access"* ]]; then
  ok "check accepts a Codex login and reports the native catalog without exposing tokens"
else
  bad "check did not accept and report the Codex login (rc=$CC_RC): $CC_OUT"
fi

for status in api-key rejected; do
  CODEX_BIN="$F/bin/codex" CODEX_FIXTURE_STATUS="$status" cellcheck 0
  [ "$CC_RC" -ne 0 ] && [[ "$CC_OUT" == *"$CODEX_AUTH"* && "$CC_OUT" != *"CELL CAN RUN A CONTROLLER"* ]] \
    && ok "check requires successful OAuth status from Codex ($status)" \
    || bad "check accepted Codex status $status: $CC_OUT"
done

printf 'CODEX_HOME=%q\n' "$F/custom-codex" >> "$F/keys.env"
CODEX_BIN="$F/bin/codex" CODEX_FIXTURE_HOME="$F/custom-codex" cellcheck 0
[ "$CC_RC" -ne 0 ] && [[ "$CC_OUT" == *"$F/custom-codex/auth.json"* ]] \
  && ok "check refuses a missing override even with a valid default login" \
  || bad "check accepted the default login when CODEX_HOME points elsewhere: $CC_OUT"
mkdir -p "$F/custom-codex"
cp "$CODEX_AUTH" "$F/custom-codex/auth.json"
CODEX_BIN="$F/bin/codex" CODEX_FIXTURE_HOME="$F/custom-codex" cellcheck 0
[ "$CC_RC" -eq 0 ] && [[ "$CC_OUT" == *"$F/custom-codex/auth.json"* ]] \
  && ok "check validates the login in the configured CODEX_HOME" \
  || bad "check rejected the login in the configured CODEX_HOME: $CC_OUT"
printf 'PI_LANE_PROVIDER=codex\nPI_LANE_MODEL=gpt-6.2-sol\n' > "$F/keys.env"

for invalid in '' 'not json' '{}' '[]' '{"tokens":[]}' \
    '{"tokens":{"id_token":"header.e30.signature","access_token":" ","refresh_token":"fixture"}}' \
    '{"tokens":{"id_token":"header.e30.signature","access_token":"fixture"}}'; do
  printf '%s' "$invalid" > "$CODEX_AUTH"
  CODEX_BIN="$F/bin/codex" cellcheck 0
  if [ "$CC_RC" -ne 0 ] && [[ "$CC_OUT" == *"CANNOT ANSWER A PROMPT"* && "$CC_OUT" == *"$CODEX_AUTH"* && "$CC_OUT" != *"CELL CAN RUN A CONTROLLER"* ]]; then
    ok "check refuses an invalid Codex store without fallback"
  else
    bad "check did not refuse the invalid Codex store (rc=$CC_RC): $CC_OUT"
  fi
done
rm -f "$CODEX_AUTH"
rm -f "$F/bin/codex"
cellcheck 0
[ "$CC_RC" -ne 0 ] && [[ "$CC_OUT" == *"$CODEX_AUTH"* ]] \
  && ok "check refuses a missing Codex login without fallback" \
  || bad "check did not explain the missing Codex login: $CC_OUT"
printf 'CODEX_API_KEY=fixture-key\n' >> "$F/keys.env"
cellcheck 0
[ "$CC_RC" -eq 0 ] && [[ "$CC_OUT" == *"the key comes from"* ]] \
  && ok "check still accepts a delivered Codex API key" \
  || bad "check rejected the delivered Codex API key: $CC_OUT"
printf '%s\n' '{"codex":{"type":"api_key","key":"fixture-key"}}' > "$AUTH"
printf 'PI_LANE_PROVIDER=codex\nPI_LANE_MODEL=gpt-6.2-sol\n' > "$F/keys.env"
cellcheck 0
[ "$CC_RC" -eq 0 ] && [[ "$CC_OUT" == *"provider store holds a usable 'codex' credential"* ]] \
  && ok "check still accepts the existing Pi-store fallback" \
  || bad "check rejected the existing Pi-store fallback: $CC_OUT"
rm -f "$F/keys.env"
seed_provider_store "$F/home"

# (a) The seeded fixture store: a POSITIVE assertion, so the arms below cannot be satisfied by an
# absence (the idiom this suite already uses: never two absences).
cellcheck 0
case "$CC_OUT" in
  *"the provider store holds a usable 'deepseek' credential"*) ok "check: reads the store and names the credential it found" ;;
  *) bad "check: never reported the provider store it is supposed to read — output: $CC_OUT" ;;
esac
# (b) Empty store, but `keys.env` carries the key: delivered, so the box CAN answer — a WARN, not a
# refusal (and never silence).
rm -f "$AUTH"
printf 'DEEPSEEK_API_KEY=sk_fixture_only\n' > "$F/keys.env"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check PASSES an empty store when \$ENV_FILE carries the key (a lane sources it — no false block)" \
                   || bad "check FALSE-BLOCKED a cell whose keys.env delivers the provider key (rc=$CC_RC): $CC_OUT"
case "$CC_OUT" in
  *"the key comes from"*"keys.env"*) ok "…and says so, naming \$ENV_FILE as the source" ;;
  *) bad "the env-delivered credential is not stated — an operator cannot tell the two states apart: $CC_OUT" ;;
esac
case "$CC_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) ok "…and still reaches the banner (the box really can answer)" ;;
  *) bad "an empty-but-repairable store lost the verdict — output: $CC_OUT" ;;
esac
# (c) Empty store AND no key in `keys.env`: the box cannot answer, so `check` must REFUSE — and the
# refusal must name the STORE, not send the operator after the provider.
rm -f "$AUTH"; : > "$F/keys.env"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check REFUSES a box with no store credential and no keys.env key (rc=$CC_RC)" \
                   || bad "check certified a box whose lanes would die at pi startup (agent-infra#2024)"
case "$CC_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) bad "check printed the CELL CAN RUN banner over a box that cannot authenticate" ;;
  *) ok "…and never prints the CELL CAN RUN banner" ;;
esac
case "$CC_OUT" in
  *"CANNOT ANSWER A PROMPT"*"credential store"*) ok "…naming the stored credential as the missing half" ;;
  *) bad "the refusal does not name the credential store — an operator would chase the provider: $CC_OUT" ;;
esac
case "$CC_OUT" in
  *"keys.env"*"repair"*) ok "…and the repair it names is the bring-up materialising the store from keys.env" ;;
  *) bad "the refusal prescribes no repair, or the wrong one: $CC_OUT" ;;
esac
# (d) An UNREADABLE store is CANNOT-VERIFY, and cannot-verify is never a pass here either.
printf 'not json at all\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check REFUSES a store it cannot read (cannot-verify is not a pass)" \
                   || bad "check accepted a cell whose credential store it could not read"
case "$CC_OUT" in
  *"not a JSON object a lane can parse"*) ok "…and says why, in the terms a LANE experiences it" ;;
  *) bad "the unreadable-store refusal is not explained: $CC_OUT" ;;
esac
# (e) A KEY pi CANNOT READ (`key: 123` makes a lane's `read()` THROW) is not a credential — but it is
# REPAIRABLE, so with nothing delivered the refusal is the "no usable credential" one, and the box is
# told to run the bring-up (which rewrites that key field). It must never be read as "present".
printf '{"deepseek":{"type":"api_key","key":123}}\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check REFUSES a store entry a lane cannot read (key is not a string)" \
                   || bad "check counted an unreadable key as a usable credential — a lane throws on that file"
case "$CC_OUT" in
  *"has no usable 'deepseek' credential"*) ok "…as \"no usable credential\", not as an unreadable file" ;;
  *) bad "the refusal does not classify the entry correctly: $CC_OUT" ;;
esac
# …and the CLI-invalid entry is ALSO reported: a POSITIVE control for the warn path, which the
# "an empty store draws NO report" arm below cannot supply (an absence assertion is satisfied by a
# warning that was deleted outright — the same trap this suite names elsewhere).
case "$CC_OUT" in
  *"the pi CLI would reject"*deepseek*) ok "…and the CLI-invalid entry IS reported (a lane is unaffected; 'pi auth' is not)" ;;
  *) bad "an entry the pi CLI rejects is SILENT in 'check' — the warn path is dead: $CC_OUT" ;;
esac
# (e2) …and with the key DELIVERED it is not a refusal at all: the bring-up rewrites that one field.
printf 'DEEPSEEK_API_KEY=sk_fixture_only\n' > "$F/keys.env"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "…and passes when keys.env delivers the key (the bring-up repairs the field)" \
                   || bad "check false-blocked a repairable entry on a box whose keys.env carries the key: $CC_OUT"
rm -f "$F/keys.env"
# (f) An OAUTH entry WITH an access token is a real credential pi can use (`auth-storage` accepts
# `{type:"oauth", access, refresh, expires}`), so it must PASS — and it must be reported as an entry
# pi can use, not refused for having no `key` field.
printf '{"deepseek":{"type":"oauth","access":"acc","refresh":"ref","expires":9999999999}}\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check PASSES a store holding an oauth credential for the provider (no false block)" \
                   || bad "check false-blocked a box whose stored credential is oauth (rc=$CC_RC): $CC_OUT"
case "$CC_OUT" in
  *"credential"*) ok "…reporting it as a credential pi can use" ;;
  *) bad "the oauth entry was not reported as a credential: $CC_OUT" ;;
esac
# (g) An entry of a type this file does not know is NOT "cannot judge, pass": nothing here may tell an
# operator a credential resolves when it has not established that. It is refused, naming the entry as
# one this check will not judge or replace — the distinction matters, because the remedy is to verify
# BY EXECUTION, not to hand-edit a file nobody understands.
printf '{"deepseek":{"type":"some_future_scheme","blob":"x"}}\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check REFUSES an entry of an unknown type (not 'cannot judge, pass')" \
                   || bad "check certified a store entry it never judged (rc=$CC_RC): $CC_OUT"
case "$CC_OUT" in
  *"will not judge or replace"*) ok "…and says exactly that, naming execution as the way to settle it" ;;
  *) bad "the unknown-type refusal does not explain itself: $CC_OUT" ;;
esac
# (h) A VALID api_key entry with NO key is a sound file that supplies NOTHING (`read()` yields no key,
# so the provider falls through to the environment a cell lane does not have). It must not be read as
# a credential — and it must not be a refusal either when `keys.env` can supply the key.
printf '{"deepseek":{"type":"api_key","env":{"DEEPSEEK_API_KEY":"from-env-map"}}}\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check refuses a keyless api_key entry when keys.env carries no key (it is not a credential)" \
                   || bad "check read an api_key entry with no key as a usable credential (pi's read() yields nothing for it)"
printf 'DEEPSEEK_API_KEY=sk_fixture_only\n' > "$F/keys.env"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "…and passes it when keys.env delivers the key (the bring-up can merge one in)" \
                   || bad "check false-blocked a keyless entry on a box whose keys.env carries the key (rc=$CC_RC): $CC_OUT"
rm -f "$F/keys.env"
# restore the fixture for every arm after this block
rm -f "$F/keys.env"; seed_provider_store "$F/home"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "the fixture verifies again once its store is restored (the seed is live, not inert)" \
                   || bad "the restored fixture still refuses — later arms would measure the wrong state: $CC_OUT"
# (j) THE KEY-QUESTION IS `read()`'s: a `!command` key is EXECUTED by pi (no environment needed), so
# it is a credential this check cannot judge — and refusing to guess is not a refusal of the box.
printf '{"deepseek":{"type":"api_key","key":"!printf %s sk-from-op"}}\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check REFUSES a '!command' key it cannot judge offline (not 'cannot judge, pass')" \
                   || bad "check passed a box on the strength of a command key it never ran"
case "$CC_OUT" in
  *"will not judge or replace"*) ok "…naming execution as the way to settle it" ;;
  *) bad "the command-key refusal does not say what to do: $CC_OUT" ;;
esac
# …and a literal key with an unusable `env` map IS a credential: pi never consults `env` for a literal.
printf '{"deepseek":{"type":"api_key","key":"sk-literal","env":null}}\n' > "$AUTH"
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check PASSES a literal key with env:null (pi ignores env for literals)" \
                   || bad "check false-blocked a working literal credential over an env field pi ignores"
seed_provider_store "$F/home"

# (i0) A STORE WITH NO ENTRIES must never be REPORTED as holding CLI-invalid ones — the warn path
# once read its own first line off by one, so a fresh cell logged "the pi CLI would reject (empty)".
rm -f "$AUTH"
cellcheck 0
case "$CC_OUT" in
  *"the pi CLI would reject"*) bad "check reported an EMPTY store as holding CLI-invalid entries: $CC_OUT" ;;
  *) ok "an absent/empty store draws NO CLI-invalid report" ;;
esac

# (i) A PROVIDER THIS FILE DOES NOT LIST must still be judged. `PI_LANE_PROVIDER=zai` is a real
# fixture in this repo (key-gate.test.sh), and an earlier "this file does not know the variable, so
# NOT VERIFIED" path printed the banner over a box with `{}` and an empty keys.env — the #2024 death,
# re-opened for every provider outside a four-name table. The variable is DERIVED now, and "no
# credential at all" is a refusal whatever the provider is called.
rm -f "$AUTH"
CC_OUT="$(PROBE_RC=0 TORTOISE_REPO= TORTOISE= CELL_HOME="$F/home" ENV_FILE="$F/keys.env" SESSION="ai2024-zai-$$" \
          PI_LANE_PROVIDER=zai \
          O="$F/o" REPO="$F/repo" HARNESS="$F/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$CC_REF" \
          PATH="$F/bin:$PATH" MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
          bash "$SUP" check 2>&1)"; CC_RC=$?
[ "$CC_RC" -ne 0 ] && ok "check REFUSES an UNLISTED lane provider with no stored credential and no keys.env key" \
                   || bad "check certified a box with no credential for PI_LANE_PROVIDER=zai (rc=$CC_RC)"
case "$CC_OUT" in
  *"ZAI_API_KEY"*) ok "…naming the DERIVED variable (ZAI_API_KEY), so the remedy is achievable" ;;
  *) bad "the refusal does not name the derived variable — the operator cannot act on it: $CC_OUT" ;;
esac
case "$CC_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) bad "check printed the CELL CAN RUN banner over a keyless zai box" ;;
  *) ok "…and never prints the CELL CAN RUN banner for it" ;;
esac
seed_provider_store "$F/home"

# ⛔ Issue 3 (#1748 review): the provisioning probe runs in the OPERATOR's shell, but the controller
# session gets a tmux-server environment plus a re-source of $ENV_FILE — so an ambient-only
# TORTOISE_REPO makes `check` pass while the refresh it blesses would resolve no checkout, refuse
# with rc=3, and leave the cell MERGE-ONLY. Pin the warning, and pin that a repo which VENDORS its
# own tool (or a value $ENV_FILE carries) draws NO warning — a false warning is its own trap.
say_case "check warns when the provisioning verdict rests on an ambient-only TORTOISE_REPO (#1748)"
cellcheck 0 "$F/tort"
case "$CC_OUT" in
  *"ambient TORTOISE_REPO"*) ok "check: an ambient-only TORTOISE_REPO is named as not delivered" ;;
  *) bad "check: ambient-only TORTOISE_REPO drew no warning — output: $CC_OUT" ;;
esac
case "$CC_OUT" in
  *"put TORTOISE_REPO="*"$F/keys.env"*) ok "check: the remedy points at \$ENV_FILE (the delivered route)" ;;
  *) bad "check: the warning does not prescribe \$ENV_FILE — output: $CC_OUT" ;;
esac
# The value $ENV_FILE carries IS delivered (the session sources it) → no warning.
printf 'TORTOISE_REPO=%s\n' "$F/tort" > "$F/keys.env"
cellcheck 0 "$F/tort"
case "$CC_OUT" in
  *"ambient TORTOISE_REPO"*) bad "check: warned even though \$ENV_FILE carries TORTOISE_REPO" ;;
  *) ok "check: a TORTOISE_REPO in \$ENV_FILE is NOT reported as ambient-only" ;;
esac
rm -f "$F/keys.env"
# A repo that vendors its own pre-flight tool does not depend on the checkout at all → no warning.
mkdir -p "$F/repo/tools"; : > "$F/repo/tools/collision_preflight.py"
cellcheck 0 "$F/tort"
case "$CC_OUT" in
  *"ambient TORTOISE_REPO"*) bad "check: warned although the repo vendors its own pre-flight tool" ;;
  *) ok "check: no warning when the repo vendors its own pre-flight tool" ;;
esac
rm -f "$F/repo/tools/collision_preflight.py"

# ── 9) HARNESS PROVENANCE: a cell cannot run a harness older than its repo (agent-infra#1745) ────
# Measured 2026-10-14 on the two live cells: each ran a harness at `e8d5ce29`, and
# `git merge-base --is-ancestor e8d5ce29 origin/main` says that commit is NOT on main's line — while
# `check` printed `CELL CAN RUN A CONTROLLER`, because it asked whether a harness EXISTED and never
# WHICH one. Both directions are pinned below: the states that MUST be refused (untracked, diverged,
# unresolved ref, a $O edited after seeding, a full disk) and the one that must NOT be (behind — main
# advances between any two commands, so refusing THAT would false-block an honest restart on a tree
# that IS on main's line). Every refusal is produced by really moving the tree, never by stubbing the
# verdict, so a mutation that neuters the gate reddens this section.
say_case "harness provenance: reports, records, refuses and mends (agent-infra#1745)"

P="$T/prov"; mkdir -p "$P/home" "$P/o" "$P/bin" "$P/untracked" "$P/lowbin"
seed_provider_store "$P/home"
ai_init_repo "$P/repo"
seed_site "$LINENO"; for f in $SEED_WORKERS; do
  : > "$P/o/$f"; : > "$P/untracked/$f"
done
write_doctor_stub "$P/o"; write_doctor_stub "$P/untracked"
printf '#!/bin/bash\nexit 0\n' > "$P/bin/gh"; chmod +x "$P/bin/gh"
# #1717: `check` refuses a cell whose $CELL_HOME lacks the record step (and its declared sibling),
# so seed the pair exactly where the shipped `start` lays it down. Without this every §9 arm that
# EXPECTS a green verdict is decided by the MISSING RECORDER rather than by the provenance/disk probe
# it means to exercise — a rule, not a count: a figure here re-stales the moment an arm is added, the
# same reason the record-dep suite's header states its labelling rule instead of a total.
stub_recorder_libs "$P/home/.pi/agent/scripts"   # also creates .../scripts/, so it precedes the recorder
printf '#!/bin/bash\nexit 0\n' > "$P/home/.pi/agent/scripts/record-review.sh"
chmod +x "$P/home/.pi/agent/scripts/record-review.sh"
stub_rail "$P"; stub_rail "$P/home/.pi/agent/scripts"   # #2176: rail source + the cell's provisioned copy
# …and the runtime-dependency probe needs `pi`, which the ubuntu CI runner does not install. GAPS
# ONLY (see `stub_missing`): `git` must stay REAL here — the provenance arms below read its output.
stub_missing "$P/bin" pi
# A tmux double so `start` is exercised without ever creating a real session: has-session is false
# until new-session "starts" one — exactly the sequence cmd_start checks after its sleep.
cat > "$P/bin/tmux" <<'SH'
#!/bin/bash
case "${1:-}" in
  has-session)
    # #2306: the doctor session is made to FAIL its launch while the controller's still succeeds, so
    # the two new-session calls are told apart by NAME (the doctor session is `cell-doctor`).
    case " $* " in *"=cell-doctor"*) [ -n "${PROV_TMUX_FAIL:-}" ] && exit 1 ;; esac
    [ -f "${PROV_TMUX_UP:-/nonexistent}" ] && exit 0; exit 1 ;;
  new-session)
    case " $* " in
      *"-s cell-doctor"*) [ -n "${PROV_TMUX_FAIL:-}" ] && { printf 'server exited unexpectedly\n' >&2; exit 1; } ;;
    esac
    : > "${PROV_TMUX_UP:-/dev/null}"; exit 0 ;;
  ls) if [ -n "${PROV_TMUX_STREAM:-}" ]; then
        # BARE names, like `tmux ls -F '#{session_name}'`: the census reads the field, not the
        # human description, so a stream of "merge-1: x" lines names no worker at all.
        printf 'merge-1\n'; i=0; while [ "$i" -lt 60000 ]; do printf 'other-%s\n' "$i"; i=$((i+1)); done; exit 0
      fi
      if [ -n "${PROV_TMUX_SESSIONS:-}" ]; then
        case " $* " in
          *" -F "*) printf '%s\n' "$PROV_TMUX_SESSIONS" | sed 's/:.*//' ;;
          *)       printf '%s\n' "$PROV_TMUX_SESSIONS" ;;
        esac
        exit 0
      fi ;;
  *) exit 0 ;;
esac
SH
chmod +x "$P/bin/tmux"
# A cmux double for the DURABLE-TERMINAL census (agent-infra#2210). The supervisor's worker count no
# longer reads tmux, so an arm that wants "a worker exists" must present it the way a cell does.
# Silent unless PROV_CMUX_TREE is set, so every other arm sees exactly what it saw before.
cat > "$P/bin/cmux" <<'SH'
#!/bin/bash
case "${1:-}" in
  tree)    [ -n "${PROV_CMUX_TREE:-}" ] && { printf '%s\n' "$PROV_CMUX_TREE"; exit 0; }; exit 1 ;;
  surface) echo 'cmux: unknown resource scope "surface"' >&2; exit 1 ;;
esac
exit 0
SH
chmod +x "$P/bin/cmux"
# A `df` stub emitting a realistic `df -Pk` line whose 4th column is 1KiB blocks. Parameterized so
# the free-space-floor arms can straddle the REAL floor: a single "nearly full" stub cannot see the
# KiB/MiB unit error, because 1 KiB is below any plausible threshold under either reading.
mkdf() { # $1 = bin dir, $2 = Available in 1KiB blocks
  mkdir -p "$1"
  cat > "$1/df" <<SH
#!/bin/bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/root 1000000 999999 $2 100%% /\n'
SH
  chmod +x "$1/df"
}
mkdf "$P/lowbin" 1           # ~0 MB
mkdf "$P/unitmid" 113664     # 111 MiB  — the PR's own measured cell
mkdf "$P/unitlow" 511999     # 499 MiB  — one MiB below the floor
mkdf "$P/unithigh" 512000    # 500 MiB  — exactly at the floor
mkdf "$P/prunebin" 921600    # 900 MiB  — above the floor, below the auto-prune trigger (1000)
mkdir -p "$P/nodfbin"
printf '#!/bin/bash\nexit 1\n' > "$P/nodfbin/df"; chmod +x "$P/nodfbin/df"   # df that CANNOT answer

PH=""; PPATH=""; PREF=""; PROV_OUT=''; PROV_RC=0
# ⛔ THE DISK IS AN EXPLICIT SEAM HERE, NOT THE HOST'S (agent-infra#1852). `check` now refuses a cell
# that cannot fit ONE lane, so the runner's own free space would decide the provenance arms — but the
# DEFAULTS BELOW ARE THE PRE-CHANGE SEMANTICS EXACTLY, and that is not tidiness: the arms in §(n)
# below are ABOUT `start`'s unattended prune, which fires only when `free < 2 x MIN_FREE_MB`. Driving
# them with a tiny floor (the first draft defaulted it to 1) made the 900MiB `prunebin` stub sit ABOVE
# the trigger, so the prune never ran and four arms went red on CI (`start did not prune even with no
# worker running`, `no KEEP line about the venv`, and the two stand-down explanations) — measured on
# this PR's own head, while the same suite was green on main. So:
#   PROV_FLOOR       -> MIN_FREE_MB. Default 500 = the shipped floor. SET BUT EMPTY leaves MIN_FREE_MB
#                       empty, which is how §h3 drives the DISK_MIN_FREE_MB -> MIN_FREE_MB inheritance.
#   PROV_DISK_FLOOR  -> DISK_MIN_FREE_MB (empty = not set).
#   PROV_TREE/_SELF/_RESERVE -> DISK_LANE_*_MB. Default **0**, i.e. the one-lane-fit arm is NEUTRALISED
#                       for every arm that is not about it — the same explicit-0 neutralisation the
#                       shipped gate honours, and the same shape spawn-gate.test.sh uses for its
#                       load/success arms. SET BUT EMPTY means "no override": the shipped derivation
#                       applies, which is what §h2 needs to measure the real numbers.
prov() {
  local sub="$1"; shift
  rm -f "$P/tmuxup"
  # ⛔ THE FOUR DISK TERMS STAY ON ONE LINE, WITH `bash "$SUP"` — do NOT re-wrap them across
  # continuations (fresh review round 8, P1 — MEASURED as CI-red on `bash-suites (3)`).
  # `disk-admission.test.sh`'s §J census reads this file for a suite that DRIVES the pre-start seam
  # (`wt_provision`) and requires an EFFECTIVE four-term neutralisation *on one line*; it is line-based
  # (`provision_neutralises_effectively`), so the identical, genuinely-effective env prefix spread over
  # three continuation lines reads as ABSENT. Measured shape: with the terms wrapped, §J reported this
  # suite as a seam driver with no neutralisation and reddened `disk-admission.test.sh`; the terms are
  # unchanged here, only their line placement is.
  PROV_OUT="$(PATH="${PPATH:+$PPATH:}$P/bin:$PATH" PROV_TMUX_UP="$P/tmuxup" \
              CELL_HOME="$P/home" ENV_FILE="$P/keys.env" SESSION="ai1745-$$" \
              O="$P/o" REPO="${PROV_REPO:-$P/repo}" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="${PREF:-origin/main}" \
              HARNESS_PIN_DIR="$P/pin" HARNESS_PIN_FILE="$P/home/.harness-path" HARNESS="$PH" \
              MIN_FREE_MB="${PROV_FLOOR-500}" DISK_MIN_FREE_MB="${PROV_DISK_FLOOR:-}" DISK_LANE_TREE_MB="${PROV_TREE-0}" DISK_LANE_SELF_MB="${PROV_SELF-0}" DISK_LANE_RESERVE_MB="${PROV_RESERVE-0}" bash "$SUP" "$sub" "$@" 2>&1)"
  PROV_RC=$?
}

# (a) UNTRACKED — the hand-placed copy, this cell's oldest failure mode.
PH="$P/untracked"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a harness with no git identity (the hand-copy case)" \
                     || bad "check: accepted an untracked harness — output: $PROV_OUT"
case "$PROV_OUT" in
  *"NO git identity"*) ok "check: names the untracked state and prescribes apply" ;;
  *) bad "check: the untracked refusal does not name the state — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"CELL CAN RUN"*) bad "check: printed the CELL CAN RUN banner for a hand-copied harness" ;;
  *) ok "check: no CELL CAN RUN banner for a hand-copied harness" ;;
esac

# (b) CURRENT — must pass, and must REPORT the commit (the #1745 indicator).
ai_worktree "$P/harness"
PH="$P/harness/scripts/orchestrator-harness"
prov check
[ "$PROV_RC" -eq 0 ] && ok "check PASSES a harness AT the ref (no false block)" \
                     || bad "check: FALSE BLOCK of a harness at origin/main — $PROV_OUT"
case "$PROV_OUT" in
  *"harness commit"*) ok "check: REPORTS the harness commit it would run (#1745 indicator)" ;;
  *) bad "check: no harness commit reported — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"CELL CAN RUN"*) ok "check: reaches the banner on a current harness" ;;
  *) bad "check: no banner on a current harness — $PROV_OUT" ;;
esac

# (c) BEHIND — on main's line, one commit back. Reported as DRIFT, NOT refused.
WANT0="$(git -C "$AI" rev-parse origin/main)"
git -C "$AI" commit -q --allow-empty -m ahead
git -C "$AI" push -q origin main
git -C "$AI" fetch -q origin
prov check
[ "$PROV_RC" -eq 0 ] && ok "check does NOT refuse a BEHIND harness (refusing it would false-block a restart)" \
                     || bad "check: FALSE BLOCK of a harness that is merely behind — $PROV_OUT"
case "$PROV_OUT" in
  *"BEHIND"*) ok "check: reports a behind harness as DRIFT (#1745 indicator)" ;;
  *) bad "check: a behind harness is not reported — $PROV_OUT" ;;
esac

# (d) DIVERGED — the measured incident: a commit off main's line.
git -C "$AI" worktree add -q -b side1745 "$P/sidewt" origin/main
: > "$P/sidewt/marker"
git -C "$P/sidewt" add -A
git -C "$P/sidewt" commit -q -m offline
git -C "$AI" worktree add -q --detach "$P/div" "$(git -C "$P/sidewt" rev-parse HEAD)"
PH="$P/div/scripts/orchestrator-harness"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a harness NOT on main's line (the measured incident)" \
                     || bad "check: accepted a diverged harness — $PROV_OUT"
case "$PROV_OUT" in
  *"NOT an ancestor"*) ok "check: decides by ANCESTRY, not a commit count" ;;
  *) bad "check: the diverged refusal does not name ancestry — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"CELL CAN RUN"*) bad "check: printed the CELL CAN RUN banner for an off-main harness" ;;
  *) ok "check: no CELL CAN RUN banner for an off-main harness" ;;
esac

# (e) APPLY — the one-step mend, and the record it writes.
prov apply
[ "$PROV_RC" -eq 0 ] && ok "apply pins a diverged harness to origin/main" || bad "apply failed: $PROV_OUT"
WANT="$(git -C "$AI" rev-parse origin/main)"
GOT="$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$P/o/.agent-infra-stamp.json" 2>/dev/null | head -1)"
[ "$GOT" = "$WANT" ] && ok "apply RECORDS the applied commit in \$O/.agent-infra-stamp.json" \
                     || bad "apply recorded '$GOT', want '$WANT' — $PROV_OUT"
[ "$WANT" != "$WANT0" ] && ok "fixture check: the ref really moved before the mend" \
                        || bad "fixture broken: origin/main did not advance, so (c)/(e) prove nothing"
[ -f "$P/home/.harness-path" ] && ok "apply records WHERE it pinned the harness" || bad "apply did not record the harness path"
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
case "$PH" in
  "$P/pin"/*/scripts/orchestrator-harness) ok "apply pinned into HARNESS_PIN_DIR/<commit>" ;;
  *) bad "apply pinned to '$PH' instead of \$HARNESS_PIN_DIR/<commit>" ;;
esac
prov check
[ "$PROV_RC" -eq 0 ] && ok "after apply, check is green — the mend closes the drift" || bad "check still refuses after apply: $PROV_OUT"
# `status` answers the question from the record, with no git access needed.
prov status
case "$PROV_OUT" in
  *"$(printf '%s' "$WANT" | cut -c1-12)"*) ok "status prints the recorded harness commit" ;;
  *) bad "status does not print the recorded commit — $PROV_OUT" ;;
esac
# ⛔ `lanes:` is the launcher's census, not `tmux ls` (agent-infra#2210): on a cell the lanes are cmux
# durable terminals, so a tmux-only count printed 0 for a busy box — and a revert must red these two.
PROV_CMUX_TREE='{"workspaces":[{"id":"ws_l9","name":"wt-lane-9"}],"screens":[{"id":"s9","workspace_id":"ws_l9","layout":{"root":{"tab_ids":["t9"]}}}],"tabs":[{"id":"t9","content_id":"term_l9"}],"terminals":[{"id":"term_l9","running":true}]}' prov status
case "$PROV_OUT" in
  *"lanes: 1"*) ok "status counts a durable-terminal lane (a cmux-only worker reads as 1)" ;;
  *) bad "status does not count a durable-terminal lane — $(printf '%s\n' "$PROV_OUT" | grep -i '^.*lanes:' || echo '<no lanes line>')" ;;
esac
prov status
case "$PROV_OUT" in
  *"lanes: 0"*) ok "…and reports an idle cell as 0 (an honest zero, not UNKNOWN, when the census answers)" ;;
  *) bad "status does not report 0 for an idle census — $(printf '%s\n' "$PROV_OUT" | grep -i '^.*lanes:' || echo '<no lanes line>')" ;;
esac
# ⛔ A `chain-*` WORKER IS A WORKER FOR THIS DECISION TOO (review finding on #2210's fix). The census
# filter in worker-terminal.sh counts `chain-<N>` (dispatch-merge.sh spawns them; they live ~90 min),
# but this count listed only lane-/fix-/merge-, so a chain-only box read "no workers" — and
# `workers_maybe_live()` is what authorises the DESTRUCTIVE cache/disk sweep to run. A census that
# reports a worker the decision cannot see is a census the decision does not have.
PROV_TMUX_SESSIONS='chain-9' prov status
case "$PROV_OUT" in
  *"lanes: 1"*) ok "status counts a chain-only worker (the census and the destructive gate are one population)" ;;
  *) bad "status reports 0 for a chain-only census — the sweep would run under a live chain worker — $(printf '%s\n' "$PROV_OUT" | grep -i '^.*lanes:' || echo '<no lanes line>')" ;;
esac

# (e2) APPLY --pin-only — the ADVANCE path a RUNNING cell uses (agent-infra#2215).
# The per-cycle self-refresh must move the pin WITHOUT re-seeding $O: seeding underneath a live controller
# swaps the helpers a loop calls while the loop itself is the old orch-loop.sh, i.e. a version skew no
# other path produces. So: the pin advances, $O and the stamp do NOT; the next `start`/`apply` closes the
# gap from the new pin. Both halves are asserted — a pin-only that never reaches $O would be a new way to
# be silently behind.
cp "$P/o/orch-loop.sh" "$P/o-orch-loop.before"
# Point the box BACK at the pre-(e) commit (a real earlier ref, so the pin must move FORWARD again) and
# hand-edit $O: a seed would erase the edit, so "$O was not re-seeded" is observable rather than implied.
# The ref itself is deliberately NOT advanced here — (f)/(g)/(h) below assert against origin/main.
git -C "$AI" worktree add -q --detach "$P/wtold" "$WANT0"
PH="$P/wtold/scripts/orchestrator-harness"
printf '%s\n' "$PH" > "$P/home/.harness-path"
printf '\n# hand edit a seed would erase\n' >> "$P/o/orch-loop.sh"
STAMP_BEFORE="$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$P/o/.agent-infra-stamp.json" 2>/dev/null | head -1)"
prov apply --pin-only
[ "$PROV_RC" -eq 0 ] && ok "apply --pin-only advances the pin" || bad "apply --pin-only failed: $PROV_OUT"
PH2="$(cat "$P/home/.harness-path" 2>/dev/null)"
case "$PH2" in
  "$P/pin/$(printf '%s' "$WANT" | cut -c1-12)"/*) ok "--pin-only moves the pin FORWARD to origin/main" ;;
  *) bad "--pin-only recorded '$PH2', expected the pin for $WANT" ;;
esac
grep -q 'hand edit a seed would erase' "$P/o/orch-loop.sh" 2>/dev/null \
  && ok "--pin-only does NOT re-seed \$O (a seed would have erased the hand edit)" \
  || bad "--pin-only overwrote \$O/orch-loop.sh — that is the version skew it exists to avoid"
STAMP_AFTER="$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$P/o/.agent-infra-stamp.json" 2>/dev/null | head -1)"
[ "$STAMP_AFTER" = "$STAMP_BEFORE" ] \
  && ok "--pin-only leaves the stamp naming what \$O actually holds (it did not run seed_and_stamp)" \
  || bad "--pin-only rewrote the stamp: '$STAMP_BEFORE' -> '$STAMP_AFTER'"
prov apply
GOT2="$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$P/o/.agent-infra-stamp.json" 2>/dev/null | head -1)"
[ "$GOT2" = "$WANT" ] \
  && ok "a following plain apply seeds \$O from the new pin — the two halves compose" \
  || bad "after apply the stamp is '$GOT2', expected $WANT — pin-only left the box unable to catch up"
cmp -s "$P/o/orch-loop.sh" "$P/o-orch-loop.before" \
  && ok "the seed erased the hand edit, so the assertion above was not vacuous" \
  || bad "even the plain apply left the hand edit in \$O/orch-loop.sh"
# Restore PH to the record: `prov` points HARNESS at whatever PH holds, and the cases below assert
# against origin/main — leaving it on the old detached worktree would make (f) fail for the wrong
# reason (a behind harness, not a post-seed edit).
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"

# (e2b) `apply --pin-only` ON A CELL WHOSE CONTROLLER IS LIVE (agent-infra#2738).
# The guard above `harness_apply` used to run BEFORE the `--pin-only` branch, so the one verb that exists
# for a running cell was refused by it — and the refusal's own message offered `--force`, which defeats the
# SAME guard on the SEEDING path, so `--force` stopped distinguishing "advance the pin" from "re-seed `$O`
# under a live loop". MEASURED 2026-10-24 19:05Z on `pi-cell-3`: the pin record named `709ceb911b03` and
# that pin directory did not exist, the repair was `apply --pin-only`, it printed
# `FATAL: a controller is RUNNING (pid 2446252)`, and `--force` was the only way through.
# ⛔ THE FIXTURE IS A REAL LIVE CONTROLLER, not a stubbed verdict: `seen_controller_pids`'s lock leg needs
# a running `bash …/orch-loop.sh` whose pid an `.orch.lock` written AFTERWARDS names (the age direction
# therefore reads "began before the lock" — a controller, not pid reuse), so the pin-only assertion below
# cannot be satisfied by a fixture the guard simply ignores. Both directions are needed: an exemption that
# had also DELETED the guard reddens the plain-apply assertion, and a missing exemption reddens the
# pin-only one.
mkdir -p "$P/lockctl"
printf '#!/bin/sh\nsleep 300\n' > "$P/lockctl/orch-loop.sh"; chmod +x "$P/lockctl/orch-loop.sh"
bash "$P/lockctl/orch-loop.sh" >/dev/null 2>&1 & _PIN_LIVE=$!
sleep 0.3
printf '%s\n' "$_PIN_LIVE" > "$P/o/.orch.lock"
# Point the box BACK at the pre-(e) pin and hand-edit $O, so "the pin advanced" and "$O was not re-seeded"
# are both observable rather than implied.
# ⛔ ASSIGNING `PH` IS NOT ENOUGH — THE RECORD MUST BE MOVED TOO, OR THE ADVANCE ARM IS VACUOUS
# (independent review of this PR, P1, and it was right). `prov` passes `HARNESS="$PH"` but the NEXT
# `apply` re-resolves the harness from `$HARNESS_PIN_FILE`, which §(e)/(e2) left naming
# `pin/<the tip>`: the post-call record would then already satisfy the "advanced" pattern and the arm
# would pass over a `--pin-only` that did NOTHING. The value written here is also the exact pi-cell-3
# shape — a record naming a pin directory that does NOT exist — so the arm exercises the repair, not a
# no-op.
PH="$P/pin/000000000000/scripts/orchestrator-harness"
printf '%s\n' "$PH" > "$P/home/.harness-path"
_REC_BEFORE="$(cat "$P/home/.harness-path" 2>/dev/null)"
printf '\n# hand edit a pin-only would erase\n' >> "$P/o/orch-loop.sh"
prov apply --pin-only
[ "$PROV_RC" -eq 0 ] \
  && ok "apply --pin-only is ALLOWED on a cell whose controller is live (the no-skew advance is reachable)" \
  || bad "apply --pin-only was REFUSED with a live controller — the guard still gates the pin-only path (rc=$PROV_RC): $PROV_OUT"
_PIN_AFTER="$(cat "$P/home/.harness-path" 2>/dev/null)"
[ "$_PIN_AFTER" != "$_REC_BEFORE" ] \
  && ok "…and it REWROTE the pin record (fixture check: it named a non-existent pin before the call)" \
  || bad "the pin record still names '$_REC_BEFORE' — `--pin-only` exited 0 without advancing anything (the reachable-but-inert mutant)"
case "$_PIN_AFTER" in
  "$P/pin/$(printf '%s' "$WANT" | cut -c1-12)"/*) ok "…and the pin really advanced to origin/main under the live controller (the measured pi-cell-3 repair)" ;;
  *) bad "--pin-only recorded '$_PIN_AFTER' instead of the pin for $WANT — the exempted path did nothing: $PROV_OUT" ;;
esac
grep -q 'hand edit a pin-only would erase' "$P/o/orch-loop.sh" 2>/dev/null \
  && ok "…and it did NOT seed \$O under the live loop (the skew the guard exists to prevent is still absent)" \
  || bad "--pin-only re-seeded \$O/orch-loop.sh — the exemption let the exempted path do the guarded thing"
# THE GUARD IS NOT GONE — the same live controller must still refuse the SEEDING path, or the exemption
# above is indistinguishable from having deleted the guard.
prov apply
[ "$PROV_RC" -ne 0 ] \
  && ok "…while a plain apply is STILL refused with a live controller (the guard kept its seeding path)" \
  || bad "a plain apply SEEDED the running cell's state dir — exempting --pin-only removed the guard instead of scoping it (rc=$PROV_RC): $PROV_OUT"
case "$PROV_OUT" in
  *"a controller is RUNNING (pid $_PIN_LIVE"*) ok "…naming the pid it can see, so the refusal is this fixture's controller" ;;
  *) bad "the refusal did not name the live pid $_PIN_LIVE — it came from something else, so the arm above proves nothing: $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"apply --pin-only"*) ok "…and it NAMES a non-destructive remedy, so an operator is not steered to the flag that defeats the guard" ;;
  *) bad "the refusal still offers only 'stop' and '--force' — the pi-cell-3 dead end (agent-infra#2738): $PROV_OUT" ;;
esac
kill -KILL "$_PIN_LIVE" 2>/dev/null; wait "$_PIN_LIVE" 2>/dev/null
rm -f "$P/o/.orch.lock"
# The control: with that controller gone the SAME plain apply seeds, which is what makes the two refusal
# assertions above attributable to the live controller rather than to some other precondition of the
# fixture.
prov apply
[ "$PROV_RC" -eq 0 ] \
  && ok "…and once the controller is gone the SAME apply seeds (the refusal was the live controller, not the fixture)" \
  || bad "a plain apply was still refused with no controller running, so the guard arms above prove nothing (rc=$PROV_RC): $PROV_OUT"
cmp -s "$P/o/orch-loop.sh" "$P/o-orch-loop.before" \
  && ok "…and that seed erased the hand edit, so the 'did NOT seed' arm above was not vacuous" \
  || bad "the control seed left the hand edit in \$O/orch-loop.sh, so 'did not seed' proved nothing"
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"

# (e3) STATUS must bound the self-refresh verdict by the LOOP's cycle, not an operator-shell default.
# A verdict older than two cycles is a fact about the PAST: with a 900 s default (the loop uses 240) a
# controller that stopped re-pinning 30 minutes ago still printed a fresh-looking line.

printf 'relation=current running=abc ref=def pin=ghi action=none rc=0 at=%s\n' \
  "$(( $(date +%s) - 1000 ))" > "$P/o/state/harness-refresh"
prov status
case "$PROV_OUT" in
  *"self-refresh STALE"*) ok "status flags a verdict older than two of the LOOP's cycles (CYC default 240)" ;;
  *) bad "status did not flag a 1000s-old self-refresh verdict: $PROV_OUT" ;;
esac
# (e3b) THE RESTART DECISION IS READABLE FROM `status` (agent-infra#2641). `restart-pending` used to be
# a word with no transition, and on a cell it was PERMANENT (the running identity was unreadable there),
# so `status` printed `harness: …[current]` and `self-refresh: restart-pending` about the same box for
# ever. The per-cycle record now carries the pending REASON and a request; `status` must print it,
# because an operator acts from this verb and a recorded decision nobody can read is not a decision.
printf 'restart request=pending requested_at=%s waited=12s requested_by=harness-refresh.sh@abc running=abc123 pin=def456 pending=deferred actuation=blocked blocked=lanes lanes=2 checked=argv,roles,tree blind=reparented-no-wrapper actuator=stop+apply+start\n' \
  "$(( $(date +%s) - 12 ))" > "$P/o/state/restart-request"
prov status
case "$PROV_OUT" in
  *"request=pending"*"pending=deferred"*) ok "status prints the restart REQUEST (the state, not just the word)" ;;
  *) bad "status does not surface the restart request: $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"actuation=blocked"*"blocked=lanes"*) ok "…including what would be interrupted (blocked=lanes)" ;;
  *) bad "status hides what blocks the restart: $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"a restart is PENDING and was NOT applied"*) ok "…and says in words that nothing was applied, naming the actuator" ;;
  *) bad "status prints the record but not what it means: $PROV_OUT" ;;
esac
# ⛔ `blocked=identity` IS NOT "something this box can see would be interrupted". On that path
# `harness-refresh.sh` returns from `set_pending` BEFORE `inflight_gate` is consulted, so no population is
# ever evaluated as the BLOCKER. The record's `lanes=` is still written — it is measured separately, before
# `set_pending`, and may legitimately be a NON-ZERO number (measured: a live `$O/lane.sh` gives
# `blocked=identity lanes=1`) — but it is not why the restart is blocked. The identity is. So the generic
# blocked sentence named a cause that does not exist and told the operator to wait for a population that
# may never be the thing holding the restart back. The identity cause needs its own arm, and it comes first.
# ⛔ AND THE SPECIMEN CARRIES A NON-ZERO lanes= ON PURPOSE: it is the HARDEST case for this arm. A record
# with `blocked=identity lanes=1` has a lane population the operator can SEE, so the generic "wait for that
# population to go idle" advice looks plausible — yet `inflight_gate` was never consulted on this path, so
# lanes= is not the blocker and waiting would never clear it. If the arm ever regresses to the generic one,
# this specimen is what catches it.
printf 'restart request=pending requested_at=%s waited=9s requested_by=harness-refresh.sh@abc running=abc123 running_from=stamp:abc123 pin=def456 pending=unprovable identity=unprovable actuation=blocked blocked=identity lanes=1 checked=argv,roles,tree blind=reparented-no-wrapper actuator=stop+apply+start\n' \
  "$(( $(date +%s) - 9 ))" > "$P/o/state/restart-request"
prov status
case "$PROV_OUT" in
  *"cannot be PROVEN"*) ok "…an unprovable IDENTITY is explained as such, on its own arm" ;;
  *) bad "status does not explain an unprovable identity: $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"would be interrupted"*) bad "an unprovable identity was explained as 'something would be interrupted' — on this path inflight_gate is never consulted, so no population is the blocker and the message names a cause that does not exist: $PROV_OUT" ;;
  *) ok "…and does NOT claim an interruption that was never established" ;;
esac
# An ABSENT record is not "nothing pending": no cycle has ever recorded one.
rm -f "$P/o/state/restart-request"
prov status
case "$PROV_OUT" in
  *"NO REQUEST RECORD"*) ok "…and an absent record is reported as absent, not as 'nothing pending'" ;;
  *) bad "an absent request record was silent: $PROV_OUT" ;;
esac

prov apply >/dev/null 2>&1   # leave the record and the seed consistent for the cases below

# (f) THE RECORD SEES A CHANGED $O — the half a commit alone cannot see.
printf '\n# hand edit\n' >> "$P/o/orch-loop.sh"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a seeded copy edited after it was recorded" \
                     || bad "check: accepted a hand-edited \$O — $PROV_OUT"
case "$PROV_OUT" in
  *"changed AFTER it was recorded"*) ok "check: names the post-seed edit" ;;
  *) bad "check: the post-seed edit is not named — $PROV_OUT" ;;
esac
prov apply >/dev/null 2>&1
prov check
[ "$PROV_RC" -eq 0 ] && ok "apply clears the post-seed drift (non-vacuity in the other direction)" \
                     || bad "re-apply did not clear the post-seed drift: $PROV_OUT"

# (g) START MENDS — the operator's "simple job of applying it there" must be ONE command.
PH="$P/div/scripts/orchestrator-harness"
prov start
[ "$PROV_RC" -eq 0 ] && ok "start succeeds having applied the harness itself (one step, no manual copy)" \
                     || bad "start failed: $(printf '%s' "$PROV_OUT" | tail -2 | tr '\n' ' ')"
GOT="$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$P/o/.agent-infra-stamp.json" 2>/dev/null | head -1)"
[ "$GOT" = "$WANT" ] && ok "start recorded origin/main's commit, not the stale tree it was pointed at" \
                     || bad "start recorded '$GOT', want '$WANT'"

# (g2) A PRESENT DOCTOR THAT FAILS TO LAUNCH IS NOT A RETIRED ARTIFACT (agent-infra#2306).
# The measured cell had the doctor at $O/cloud-cell-doctor.sh — `doctor_path` had already succeeded, or
# it would have warned the other way — while `tmux new-session` printed "server exited unexpectedly"
# into a DISCARDED stderr. `start` then reported "cloud-cell-doctor.sh not shipped" (a false CAUSE:
# #2160's retirement message, for a file that was right there) and returned 0 (a false SUCCESS).
PROV_TMUX_FAIL=1 prov start
case "$PROV_OUT" in
  *"not shipped"*) bad "start: blamed a retired artifact for a LAUNCH failure (the doctor is IN \$O)" ;;
  *) ok "start: does not report a doctor that is present as 'not shipped'" ;;
esac
case "$PROV_OUT" in
  *"LAUNCH failure"*) ok "start: names the launch failure for what it is" ;;
  *) bad "start: the launch failure is not named — $(printf '%s' "$PROV_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
case "$PROV_OUT" in
  *"server exited unexpectedly"*) ok "start: carries tmux's own stderr into the report (it was discarded)" ;;
  *) bad "start: tmux's stderr was dropped — $(printf '%s' "$PROV_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
[ "$PROV_RC" -ne 0 ] && ok "start: a present-but-unlaunchable doctor is NOT a successful start" \
                     || bad "start: returned 0 with no doctor loop running (a false success)"
# …and the POSITIVE control: the same fixture WITHOUT the launch failure starts the doctor loop and
# returns 0, so the arm above is decided by the failure and not by a fixture that always fails.
prov start
[ "$PROV_RC" -eq 0 ] && case "$PROV_OUT" in *"doctor loop started"*) ok "start: the same fixture with a working tmux starts the doctor loop (non-vacuity)" ;; *) bad "start: no doctor-loop start reported — $(printf '%s' "$PROV_OUT" | tail -2 | tr '\n' ' ')" ;; esac \
                     || bad "start: the control arm failed — $(printf '%s' "$PROV_OUT" | tail -2 | tr '\n' ' ')"

# (h) THE FREE-SPACE FLOOR — a full disk is what breaks a cell FIRST, and it used to read healthy.
# ⛔ PH is re-read from the record FIRST: (g) left it pointing at the diverged tree, so without this
# the two assertions below pass because the HARNESS is refused, not because the disk is — a false
# pass in the test itself (found by mutating the floor to `if false` and watching it stay green).
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
# These arms are ABOUT the shipped 500MB floor, so they set it explicitly and NEUTRALISE the
# one-lane-fit predicate #1852 added on the same reading: two predicates read the same `df`, and an arm
# that does not say which one it is testing proves neither. The neutralisation is the three overrides
# `spawn-gate.sh` honours, with an explicit 0 (which is also `prov()`'s default — spelled here so the
# arm states what it relies on).
PROV_FLOOR=500; PROV_TREE=0; PROV_SELF=0; PROV_RESERVE=0
PPATH="$P/lowbin"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a cell below the free-space floor (the full-disk false pass)" \
                     || bad "check: accepted a cell with ~0MB free — $PROV_OUT"
# ⛔ Match the DIE text, not the far weaker `*"free on"*` the warning line also satisfies (the old
# pattern was green under the `if false` mutation, so it did not pin the refusal at all).
case "$PROV_OUT" in
  *"below the "*"MB floor"*) ok "check: the refusal is the free-space FLOOR die, not a coincidental refusal" ;;
  *) bad "check: the disk refusal is not the floor message — $PROV_OUT" ;;
esac
# ⛔ THE UNIT, PINNED. `free_mb` reads `df -Pk`, whose 4th column is 1KiB blocks; treating it as MiB
# made the 500 "MB" floor 500 KiB, so the PR's own measured 111 MiB cell read HEALTHY. These
# fixtures straddle the real floor and are the only arms that can see the unit.
PPATH="$P/unitmid"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES the measured 111MiB cell (the floor is no longer 1000x too low)" \
                     || bad "check: accepted 111MiB free — the KiB/MiB unit bug is back — $PROV_OUT"
PPATH="$P/unitlow"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES just BELOW the 500MiB floor" \
                     || bad "check: accepted 499MiB free — $PROV_OUT"
PPATH="$P/unithigh"
prov check
[ "$PROV_RC" -eq 0 ] && ok "check PASSES exactly AT the 500MiB floor when one lane fits (no false block; the floor arm alone)" \
                     || bad "check: FALSE BLOCK at 500MiB free — $PROV_OUT"
# ⛔ An unreadable df is cannot-verify, never a pass: a cell whose floor cannot be measured must not
# be blessed as able to run a controller.
PPATH="$P/nodfbin"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES when df cannot answer (cannot-verify is not a pass)" \
                     || bad "check: accepted a cell whose free space could not be read — $PROV_OUT"
case "$PROV_OUT" in
  *"cannot read the free space"*) ok "check: names the unreadable-df state" ;;
  *) bad "check: the unreadable-df refusal is not explained — $PROV_OUT" ;;
esac
PPATH=""

# ── (h2) ONE LANE MUST FIT — the SAME predicate the dispatch gate admits on (agent-infra#1852) ─────
# The issue's thesis, one instrument over: `check` used to admit on `free >= MIN_FREE_MB` alone, so a
# cell could be certified HEALTHY at 1,469MB while the dispatch gate refused every spawn because one
# lane's tree did not fit. #2721/#3395 closed the dispatch half; these arms pin the `check` half.
# ⛔ TWO ADMISSION BOUNDS, AND THE REFERENCE IS THE BINDING ONE (review round 7, P1). The dispatch
# gate admits TWICE: `disk_lane_need` inside `run_agent` (class from the target's markers) and, one
# step EARLIER at `wt_provision`, `disk_worktree_need` — which charges the python class
# UNCONDITIONALLY, so it is TARGET-INDEPENDENT and sits ABOVE the live arm on any plain target. Every
# worktree-creating path (`fix-one.sh`, `adopt-fix.sh`, `dispatch-merge.sh`) refuses at the SEAM, so a
# `check` that asserted only the live arm certified this fleet's own plain-target harness cell at
# 2,064MB while every lane checkout was refused at 8,144MB — #1852's false PASS narrowed, not closed.
# These arms drive BOTH numbers out of the shipped gate and demand `check` refuse below their maximum.
say_case "check refuses a cell that cannot fit ONE lane — on spawn-gate.sh's own numbers (#1852)"
GATE="$HERE/orchestrator-harness/spawn-gate.sh"
# ⛔ BOTH REFERENCES CLEAR THE DISK_LANE_* KNOBS. `prov()` neutralises them (0), so a cell that
# exports the documented `DISK_LANE_SELF_MB` remedy would otherwise move the reference and not the
# subject — the suite's own false red (recorded as a review observation, closed here).
gate_need() { # gate_need <target> <floor-mb> -> the LIVE arm's MB, per spawn-gate.sh itself
  env -u MIN_FREE_MB -u DISK_LANE_TREE_MB -u DISK_LANE_SELF_MB -u DISK_LANE_RESERVE_MB \
    DISK_MIN_FREE_MB="$2" bash -c 'set -u; . "$1" >/dev/null 2>&1 || exit 3; set -- $(disk_lane_costs "$2"); disk_lane_need "$1" "$2" "$3"' _ "$GATE" "$1" 2>/dev/null
}
gate_worktree_need() { # gate_worktree_need <floor-mb> -> the PRE-START seam's MB, per spawn-gate.sh
  env -u MIN_FREE_MB -u DISK_LANE_TREE_MB -u DISK_LANE_SELF_MB -u DISK_LANE_RESERVE_MB \
    DISK_MIN_FREE_MB="${1:-500}" bash -c 'set -u; . "$1" >/dev/null 2>&1 || exit 3; disk_worktree_need' _ "$GATE" 2>/dev/null
}
gate_worktree_need_ovr() { # gate_worktree_need_ovr <SELF_MB> <floor-mb> -> the seam with ONE override
  env -u MIN_FREE_MB -u DISK_LANE_TREE_MB -u DISK_LANE_RESERVE_MB DISK_LANE_SELF_MB="$1" \
    DISK_MIN_FREE_MB="${2:-500}" bash -c 'set -u; . "$1" >/dev/null 2>&1 || exit 3; disk_worktree_need' _ "$GATE" 2>/dev/null
}
gate_lane_costs() { # gate_lane_costs <target> <floor-mb> -> "<tree> <self> <reserve>", per spawn-gate.sh
  env -u MIN_FREE_MB -u DISK_LANE_TREE_MB -u DISK_LANE_SELF_MB -u DISK_LANE_RESERVE_MB \
    DISK_MIN_FREE_MB="$2" bash -c 'set -u; . "$1" >/dev/null 2>&1 || exit 3; disk_lane_costs "$2"' _ "$GATE" "$1" 2>/dev/null
}
PROV_FLOOR=500; PROV_TREE=; PROV_SELF=; PROV_RESERVE=    # the SHIPPED derivation, no overrides
REF_PLAIN="$(gate_need "$P/repo" 500)"
case "${REF_PLAIN:-}" in
  ''|*[!0-9]*) bad "could not read spawn-gate.sh's own lane requirement (got '${REF_PLAIN:-}') — every arm below would be vacuous"; REF_PLAIN=2064 ;;
esac
# The CLASS and TERMS the live arm charges for this fixture, straight out of the shipped gate — the
# reference the mirror's classifier is graded against below.
REF_PLAIN_TERMS="$(gate_lane_costs "$P/repo" 500)"
read -r REF_PLAIN_TREE REF_PLAIN_SELF REF_PLAIN_RES <<<"${REF_PLAIN_TERMS:-}"
case "${REF_PLAIN_TREE}${REF_PLAIN_SELF}${REF_PLAIN_RES}" in
  ''|*[!0-9]*) bad "could not read spawn-gate.sh's own PLAIN lane costs (got '${REF_PLAIN_TERMS:-}')"; REF_PLAIN_TREE=64; REF_PLAIN_SELF=64; REF_PLAIN_RES=2000 ;;
esac
[ "$REF_PLAIN" -gt 500 ]; rc=$?
[ "$rc" -eq 0 ] && ok "spawn-gate.sh's LIVE arm requirement for a NON-python target is ${REF_PLAIN}MB, strictly ABOVE the 500MB floor — the band this change closes is real" \
                || bad "the reference requirement ${REF_PLAIN}MB is not above the floor — these arms cannot see the band"
REF_WT="$(gate_worktree_need 500)"
case "${REF_WT:-}" in
  ''|*[!0-9]*) bad "could not read spawn-gate.sh's own PRE-START seam requirement (got '${REF_WT:-}')"; REF_WT=8144 ;;
esac
[ "$REF_WT" -gt "$REF_PLAIN" ]; rc=$?
[ "$rc" -eq 0 ] && ok "the PRE-START seam needs ${REF_WT}MB vs the live arm's ${REF_PLAIN}MB for this PLAIN target — the binding bound is the seam, and it is the one check must ask against" \
                || bad "the seam (${REF_WT}MB) is not above the live arm (${REF_PLAIN}MB) on a plain target — this fixture cannot show the false pass, so every arm below is vacuous"
REF_BIND="$REF_PLAIN"; [ "$REF_WT" -gt "$REF_BIND" ] && REF_BIND="$REF_WT"
mkdf "$P/needbelow" $(( (REF_BIND - 1) * 1024 ))
PPATH="$P/needbelow"; prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES at ${REF_BIND}MB-1: ABOVE the floor, BELOW the BINDING lane requirement (the false pass in this issue's title)" \
                     || bad "check certified a cell one MB short of the binding requirement — the band is still open"
case "$PROV_OUT" in
  *"it needs ${REF_BIND}MB"*) ok "…and the refusal names the binding requirement, so an operator can recompute it against the box" ;;
  *) bad "the refusal does not name the binding requirement — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"PRE-START worktree seam"*) ok "…and names WHICH bound binds (the pre-start seam every wt_provision caller refuses on)" ;;
  *) bad "the refusal does not name the binding instrument — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *": ${REF_PLAIN}MB = max(tree "*) ok "…and still reports the live arm's own number (${REF_PLAIN}MB), so both are recomputable" ;;
  *) bad "the refusal hides the live arm's number — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"below the 500MB floor"*) bad "the refusal is the FLOOR die, not the lane-fit arm — the arm would pass against the pre-fix script too" ;;
  *) ok "…and it is NOT the floor die (the floor is satisfied at ${REF_BIND}MB) — the NEW arm decided it" ;;
esac
mkdf "$P/needat" $(( REF_BIND * 1024 ))
PPATH="$P/needat"; prov check
[ "$PROV_RC" -eq 0 ] && ok "check PASSES exactly AT the binding lane requirement (inclusive boundary, no false block)" \
                     || bad "check: FALSE BLOCK at exactly the binding requirement — $PROV_OUT"
case "$PROV_OUT" in
  *"ONE lane needs ${REF_BIND}MB"*) ok "…and reports the requirement it admitted on" ;;
  *) bad "check did not report the requirement it used — $PROV_OUT" ;;
esac
# ⛔ THE CLASSIFIER HALF IS PINNED BEHAVIOURALLY, NOT BY THE ASSERTION'S PROSE (fresh review round 8,
# P2 — MEASURED). `need = max(live, seam)` and the seam charges the PYTHON class unconditionally, so
# `need == seam` in EVERY configuration: a `sup_python_target` mutant (markers ignored, or every target
# read as python) moves no refusal/pass boundary, and the boundary arms beside it stayed green under
# both.
# What DOES move is the class and the terms the verdict prints — so that is what is graded here, against
# `disk_lane_costs`'s own answer for the same fixture. Measured pre-fix: `sup_python_target() { return 1; }`
# printed `[plain]: 2064MB` for the PYTHON fixture and `{ return 0; }` printed `[python]: 8144MB` for
# the plain one; each reddens exactly one of these two arms.
case "$PROV_OUT" in
  *"[plain]: ${REF_PLAIN}MB = max(tree ${REF_PLAIN_TREE}, self ${REF_PLAIN_SELF})MB + ${REF_PLAIN_RES}MB reserve"*)
     ok "…and it prints the PLAIN class with spawn-gate.sh's own plain terms (${REF_PLAIN_TREE}/${REF_PLAIN_SELF} + ${REF_PLAIN_RES}) — the classifier is load-bearing, not a log decoration" ;;
  *) bad "the live arm's printed class/terms do not match the shipped gate's PLAIN derivation (want '[plain]: ${REF_PLAIN}MB = max(tree ${REF_PLAIN_TREE}, self ${REF_PLAIN_SELF})MB + ${REF_PLAIN_RES}MB reserve') — $PROV_OUT" ;;
esac
# ⛔ A PYTHON TARGET MUST BE DISCRIMINATED FROM A PLAIN ONE. This is the half that made the measured
# cells unable to work (a tortoise lane materialises ~6GB of venv on a cold cache; an agent-infra
# worktree installs nothing). A mirror that stopped reading package-manager markers would answer the
# same number for both and judge every cell as cheap — the "one global constant" failure #1852
# explicitly rejects.
cp -a "$P/repo" "$P/pyrepo"
: > "$P/pyrepo/pyproject.toml"
REF_PY="$(gate_need "$P/pyrepo" 500)"
[ "${REF_PY:-0}" -gt "$REF_PLAIN" ]; rc=$?
[ "$rc" -eq 0 ] && ok "a PYTHON target costs more than a plain one at the same floor (${REF_PY}MB vs ${REF_PLAIN}MB) — the derivation is target-specific" \
                || bad "the python target was not discriminated (${REF_PY:-?} vs ${REF_PLAIN}) — the marker set or the constants are not applied"
REF_PY_TERMS="$(gate_lane_costs "$P/pyrepo" 500)"
read -r REF_PY_TREE REF_PY_SELF REF_PY_RES <<<"${REF_PY_TERMS:-}"
case "${REF_PY_TREE}${REF_PY_SELF}${REF_PY_RES}" in
  ''|*[!0-9]*) bad "could not read spawn-gate.sh's own PYTHON lane costs (got '${REF_PY_TERMS:-}')"; REF_PY_TREE=350; REF_PY_SELF=6144; REF_PY_RES=2000 ;;
esac
PROV_REPO="$P/pyrepo"
mkdf "$P/pybelow" $(( (REF_PY - 1) * 1024 ))
PPATH="$P/pybelow"; prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a python-target cell one MB short of ITS lane cost (${REF_PY}MB) — the ~8GB band, not the 500MB floor" \
                     || bad "check certified a python cell the dispatch gate would refuse every spawn on — $PROV_OUT"
mkdf "$P/pyat" $(( REF_PY * 1024 ))
PPATH="$P/pyat"; prov check
[ "$PROV_RC" -eq 0 ] && ok "check PASSES a python-target cell AT its lane cost (no false block on a cell that really can work)" \
                     || bad "check: FALSE BLOCK of a python cell at exactly ${REF_PY}MB — $PROV_OUT"
# …and the class it PRINTED for that fixture is the python one, with the gate's own python terms. This is
# the arm that reddens when the marker classifier stops reading markers (or reads every target as python).
case "$PROV_OUT" in
  *"[python]: ${REF_PY}MB = max(tree ${REF_PY_TREE}, self ${REF_PY_SELF})MB + ${REF_PY_RES}MB reserve"*)
     ok "…and it prints the PYTHON class with spawn-gate.sh's own python terms (${REF_PY_TREE}/${REF_PY_SELF} + ${REF_PY_RES}) — a mirror that stopped reading markers cannot pass this" ;;
  *) bad "the live arm did NOT print the python class/terms for a python fixture (want '[python]: ${REF_PY}MB = max(tree ${REF_PY_TREE}, self ${REF_PY_SELF})MB + ${REF_PY_RES}MB reserve') — the classifier is inert — $PROV_OUT" ;;
esac
PROV_REPO=""

# ⛔ THE REFUSAL MUST PRINT THE **EFFECTIVE** TERMS (review round 7, Issue 2). `DISK_LANE_SELF_MB` is
# not an exotic knob: it is the remedy `spawn-gate.sh`'s own refusal text recommends. The pre-fix line
# interpolated the shipped CONSTANTS while refusing on overridden terms, so the operator who took the
# documented remedy got three numbers that did not add up to the verdict — in a line whose whole point
# is that they can recompute it instead of taking it on faith.
say_case "the lane-fit refusal prints the EFFECTIVE terms, so an override can recompute its own verdict (#1852)"
REF_OVR="$(gate_worktree_need_ovr 2048 500)"
case "${REF_OVR:-}" in
  ''|*[!0-9]*) bad "could not read the seam's requirement under DISK_LANE_SELF_MB=2048 (got '${REF_OVR:-}')"; REF_OVR=4048 ;;
esac
[ "$REF_OVR" -ne "$REF_WT" ]; rc=$?
[ "$rc" -eq 0 ] && ok "DISK_LANE_SELF_MB=2048 MOVES the seam's own requirement (${REF_OVR}MB vs ${REF_WT}MB shipped) — the override is load-bearing, not decorative" \
                || bad "the override did not move the reference (${REF_OVR}MB == ${REF_WT}MB) — the arm below would grade nothing"
PROV_TREE=; PROV_SELF=2048; PROV_RESERVE=
mkdf "$P/ovrbelow" $(( (REF_OVR - 1) * 1024 ))
PPATH="$P/ovrbelow"; prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES at ${REF_OVR}MB-1 under DISK_LANE_SELF_MB=2048 (the override reaches the admission bound)" \
                     || bad "check admitted at ${REF_OVR}MB-1 with DISK_LANE_SELF_MB=2048 — the override did not reach the bound — $PROV_OUT"
case "$PROV_OUT" in
  *"self 2048)MB"*) ok "…and the message carries the EFFECTIVE self term (2048), not the shipped constant" ;;
  *) bad "the message does not carry the effective self term — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *6144*) bad "the message still prints the shipped 6144 constant, so its arithmetic cannot reproduce the ${REF_OVR}MB it refused on — the Issue-2 defect" ;;
  *) ok "…and does NOT print the shipped 6144 constant it did not use" ;;
esac
case "$PROV_OUT" in
  *"it needs ${REF_OVR}MB"*) ok "…and the refusal's own arithmetic is recomputable: max(tree, self 2048) + 2000 = ${REF_OVR}MB" ;;
  *) bad "the refusal does not name ${REF_OVR}MB — $PROV_OUT" ;;
esac
mkdf "$P/ovrat" $(( REF_OVR * 1024 ))
PPATH="$P/ovrat"; prov check
[ "$PROV_RC" -eq 0 ] && ok "check PASSES exactly AT the overridden requirement (no false block from honouring the override)" \
                     || bad "check: FALSE BLOCK at exactly the overridden requirement ${REF_OVR}MB — $PROV_OUT"
unset PROV_TREE PROV_SELF PROV_RESERVE

# ── (h3) ONE FLOOR, WHICHEVER KNOB SETS IT (agent-infra#1852) ────────────────────────────────────
# `spawn-gate.sh`'s `DISK_MIN_FREE_MB` defaults to `MIN_FREE_MB` when unset, and this file's
# `MIN_FREE_MB` defaults to `DISK_MIN_FREE_MB` when unset. Between them ONE floor reaches both
# instruments, so an operator who sets only one knob can no longer open a band — which is exactly the
# residual `spawn-gate.sh` used to carry as a comment.
say_case "MIN_FREE_MB and DISK_MIN_FREE_MB bind each other — one floor, two spellings (#1852)"
PROV_FLOOR=; PROV_DISK_FLOOR=2000; PROV_TREE=0; PROV_SELF=0; PROV_RESERVE=0
mkdf "$P/disklow" $(( 1500 * 1024 ))
PPATH="$P/disklow"; prov check
if [ "$PROV_RC" -ne 0 ]; then
  case "$PROV_OUT" in
    *"below the 2000MB floor"*) ok "with MIN_FREE_MB UNSET, DISK_MIN_FREE_MB=2000 IS the floor check enforces (the knob the dispatch gate reads)" ;;
    *) bad "check did not take DISK_MIN_FREE_MB as its floor — $PROV_OUT" ;;
  esac
else
  bad "check certified a cell at 1500MB under DISK_MIN_FREE_MB=2000 — the band re-opened from the other side"
fi
PPATH=""
for badfloor in abc 000; do
  PROV_DISK_FLOOR="$badfloor"; prov check
  if [ "$PROV_RC" -ne 0 ]; then
    case "$PROV_OUT" in
      *DISK_MIN_FREE_MB*) ok "DISK_MIN_FREE_MB=$badfloor is refused at LOAD and named as the knob that was wrong (not as MIN_FREE_MB)" ;;
      *) bad "the load refusal for DISK_MIN_FREE_MB=$badfloor does not name it — $PROV_OUT" ;;
    esac
  else
    bad "DISK_MIN_FREE_MB=$badfloor was ACCEPTED as a floor — it can never fire, or it means zero"
  fi
done
# ⛔ WHEN BOTH FLOOR KNOBS ARE SET AND DIFFER, THE DIVERGENCE IS RECORDED — admission is unchanged, but
# it cannot be silent (review round 7, non-blocking observation). `MIN_FREE_MB` wins HERE while the
# dispatch gate reads `DISK_MIN_FREE_MB`, so the two instruments bound different floors; the harmful
# pair is a stale keys.env beside a newer plist, which is the direction this PR's own comment names.
say_case "two floor spellings that disagree are RECORDED, without changing admission (#1852)"
PROV_FLOOR=2000; PROV_DISK_FLOOR=3000; PROV_TREE=0; PROV_SELF=0; PROV_RESERVE=0
mkdf "$P/floordisagree" $(( 2500 * 1024 ))
PPATH="$P/floordisagree"; prov check
case "$PROV_OUT" in
  *"DISK_MIN_FREE_MB=3000 DISAGREE"*) ok "a MIN_FREE_MB/ DISK_MIN_FREE_MB split is named in the log, with both values" ;;
  *) bad "the two floors disagree silently — $PROV_OUT" ;;
esac
[ "$PROV_RC" -eq 0 ] && ok "…and admission is NOT changed by the warning: 2500MB is still admitted on MIN_FREE_MB=2000 (the documented precedence decides, not the warning)" \
                   || bad "the divergence warning changed admission — check refused a cell at 2500MB under a 2000MB floor — $PROV_OUT"
PROV_FLOOR=2000; PROV_DISK_FLOOR=2000
prov check
case "$PROV_OUT" in
  *DISAGREE*) bad "the warning fired for a MATCHED pair — it would train an operator to ignore it" ;;
  *) ok "…and a matched pair produces no warning (the arm above is not an always-on line)" ;;
esac
PROV_DISK_FLOOR=
# ── reset to the PRE-CHANGE semantics for every arm below (§10 onward): shipped floor, lane-fit off.
unset PROV_FLOOR PROV_DISK_FLOOR PROV_TREE PROV_SELF PROV_RESERVE
PPATH=""

# (i) UNRESOLVABLE REF — cannot-verify must never be read as a pass.
PREF="origin/nope"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES when the ref cannot be resolved (cannot-verify is not a pass)" \
                     || bad "check: accepted an unresolvable ref — $PROV_OUT"
case "$PROV_OUT" in
  *"cannot verify"*) ok "check: names the unverifiable state" ;;
  *) bad "check: the unresolvable-ref refusal is not explained — $PROV_OUT" ;;
esac
PREF=""

# (j) A REPO NAMED BY A LINKED WORKTREE IS ACCEPTED — `REPO/.git` is a FILE there, and the old `-d`
# test refused it with "FATAL: no git repo", a false block that forced a full clone to exist.
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
git -C "$P/repo" worktree add -q --detach "$P/repowt" HEAD 2>/dev/null || true
PROV_OUT="$(PATH="$P/bin:$PATH" CELL_HOME="$P/home" ENV_FILE="$P/keys.env" SESSION="ai1745-$$" \
            O="$P/o" REPO="$P/repowt" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
            HARNESS_PIN_FILE="$P/home/.harness-path" HARNESS="$PH" \
            MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
            bash "$SUP" check 2>&1)"
PROV_RC=$?
case "$PROV_OUT" in
  *"no git repo at"*|*"is not a git checkout"*) bad "check FALSE-BLOCKED a linked-worktree REPO" ;;
  *) ok "check accepts a linked-worktree REPO (.git is a file, not a directory)" ;;
esac

# ── (k) A DIRTY HARNESS TREE IS NOT `current` ────────────────────────────────────────────────────
# `stamp_write` recorded `agentInfraDirty` and NOTHING read it, so a tree whose HEAD equalled the ref
# but whose working tree carried hand edits was seeded and blessed: `check` answered "which commit
# will run?" with the ref while the running bytes were something else. Both directions are pinned — a
# dirty SOURCE tree, and a source edited AFTER the record (which the $O-only payload hash cannot
# see) — plus the RECORDED field, which must be consulted rather than be decorative.
say_case "harness provenance: a dirty tree is refused, never read as current (#1745)"
ai_worktree "$P/dirty"
PH="$P/dirty/scripts/orchestrator-harness"
prov check
[ "$PROV_RC" -eq 0 ] && ok "fixture: a CLEAN worktree at the ref passes before the dirty arm" \
                     || bad "fixture broken: a clean worktree was refused — $PROV_OUT"
printf '\n# operator hand-edit, uncommitted\n' >> "$P/dirty/scripts/orchestrator-harness/orch-loop.sh"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a harness tree with UNCOMMITTED changes at the ref" \
                     || bad "check: accepted a dirty harness (agentInfraDirty not consulted) — $PROV_OUT"
case "$PROV_OUT" in
  *"UNCOMMITTED"*) ok "check: names the dirty working tree" ;;
  *) bad "check: the dirty refusal is not explained — $PROV_OUT" ;;
esac
case "$PROV_OUT" in
  *"CELL CAN RUN"*) bad "check: printed the CELL CAN RUN banner for a dirty harness" ;;
  *) ok "check: no CELL CAN RUN banner for a dirty harness" ;;
esac
# apply MENDS a dirty tree (it must not read it as `unchanged`), without touching it in place.
prov apply
[ "$PROV_RC" -eq 0 ] && ok "apply MENDS a dirty-at-the-ref tree (pins a clean worktree)" \
                     || bad "apply refused a dirty tree instead of mending it: $PROV_OUT"
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
prov check
[ "$PROV_RC" -eq 0 ] && ok "after the mend, check is green — a dirty tree is repairable" \
                     || bad "check still refuses after the mend: $PROV_OUT"
# Direction (b): edit the SOURCE after a clean record. Only $O is re-hashed, so this used to pass.
printf '\n# hand-edit to the SOURCE, after the record\n' >> "$PH/merge-one.sh"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a SOURCE edited after the record (the \$O-only hash misses it)" \
                     || bad "check: accepted a post-record SOURCE edit — $PROV_OUT"
prov apply >/dev/null 2>&1
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
prov check
[ "$PROV_RC" -eq 0 ] && ok "the mend also clears a post-record source edit" \
                     || bad "re-apply did not clear the source edit: $PROV_OUT"
# The RECORDED bit is consulted too: a dirty SEED whose source was since cleaned still has a record
# whose commit does not describe the seeded bytes.
sed 's/"agentInfraDirty": false/"agentInfraDirty": true/' "$P/o/.agent-infra-stamp.json" > "$P/o/stamp.tmp" \
  && mv "$P/o/stamp.tmp" "$P/o/.agent-infra-stamp.json"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a record stamped DIRTY (the field is read, not decorative)" \
                     || bad "check: accepted a record with agentInfraDirty=true — $PROV_OUT"
case "$PROV_OUT" in
  *"CLEAN"*) ok "check: names the dirty RECORD" ;;
  *) bad "check: the dirty-record refusal is not explained — $PROV_OUT" ;;
esac
# A missing field is cannot-verify, never clean (mirrors check-version-stamp.mjs).
grep -v 'agentInfraDirty' "$P/o/.agent-infra-stamp.json" > "$P/o/stamp.tmp" && mv "$P/o/stamp.tmp" "$P/o/.agent-infra-stamp.json"
prov check
[ "$PROV_RC" -ne 0 ] && ok "check REFUSES a record with NO dirty field (cannot-verify is not clean)" \
                     || bad "check: treated an absent agentInfraDirty as clean — $PROV_OUT"
prov apply >/dev/null 2>&1
prov check
[ "$PROV_RC" -eq 0 ] && ok "the mend rewrites a usable record (cleanup for the arms below)" \
                     || bad "cleanup apply failed: $PROV_OUT"

# ── (l) HARNESS_PIN_DIR IS `rm -rf`'d: a POSITIVE allow, not three deny-listed strings ────────────
say_case "harness apply refuses an unsafe HARNESS_PIN_DIR (#1745)"
mkdir -p "$P/pinguard/home" "$P/pinguard/scripts"
printf 'SECRET\n' > "$P/pinguard/home/keys.env"
printf 'hand copy\n' > "$P/pinguard/scripts/orch-loop.sh"
PH="$P/div/scripts/orchestrator-harness"   # stale, so the REPLACE branch (the `rm -rf`) runs
PING_OUT=''; PING_RC=0
ping() { # $1 = HARNESS_PIN_DIR
  PING_OUT="$(PATH="$P/bin:$PATH" CELL_HOME="$P/pinguard/home" ENV_FILE="$P/pinguard/home/keys.env" \
              SESSION="ai1745-pin-$$" O="$P/pinguard/home/orchestrator" REPO="$P/repo" \
              HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_PIN_DIR="$1" \
              HARNESS_PIN_FILE="$P/pinguard/home/.harness-path" HARNESS="$PH" bash "$SUP" apply 2>&1)"
  PING_RC=$?
}
ping "$P/pinguard/home"
[ "$PING_RC" -ne 0 ] && ok "apply REFUSES a HARNESS_PIN_DIR that CONTAINS the cell home" \
                     || bad "apply accepted a pin dir over the cell home — $PING_OUT"
[ -f "$P/pinguard/home/keys.env" ] && ok "the cell home survived the refused apply (no rm -rf)" \
                                   || bad "apply DELETED the cell home (keys.env gone) — SILENT DESTRUCTION"
ping "$P/pinguard/scripts"
[ "$PING_RC" -ne 0 ] && ok "apply REFUSES a non-empty dir that is not a linked worktree" \
                     || bad "apply accepted an unowned non-empty dir — $PING_OUT"
[ -f "$P/pinguard/scripts/orch-loop.sh" ] && ok "the operator's hand copy survived the refused apply" \
                                          || bad "apply DELETED an operator's hand copy"

# ── (m) A FAILED `git fetch` MUST NOT SPLIT `check` FROM `start`/`apply` ─────────────────────────
# Measured divergence: with the origin unreachable and $HARNESS already AT the ref, `check` printed
# CELL CAN RUN while `start`/`apply` died — a false PASS on the exact question `check` answers. Once
# the ref resolves locally, a failed fetch cannot change what would be pinned, so the verbs agree.
say_case "a failed git fetch does not make check green while start dies (#1745)"
git clone -q "$AI_ORIGIN" "$P/fetchrepo"
git -C "$P/fetchrepo" remote set-url origin "$P/gone.git"
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
FETCH_OUT=''; FETCH_RC=0
fetch_prov() { # $1 = subcommand
  rm -f "$P/tmuxup.fetch"
  FETCH_OUT="$(PATH="$P/bin:$PATH" PROV_TMUX_UP="$P/tmuxup.fetch" CELL_HOME="$P/home" \
              ENV_FILE="$P/keys.env" SESSION="ai1745-fetch-$$" O="$P/o" REPO="$P/repo" \
              HARNESS_REPO="$P/fetchrepo" HARNESS_FETCH=1 HARNESS_REF=origin/main \
              HARNESS_PIN_DIR="$P/fetchpin" HARNESS_PIN_FILE="$P/home/.harness-path" HARNESS="$PH" \
              bash "$SUP" "$1" 2>&1)"
  FETCH_RC=$?
}
fetch_prov check
[ "$FETCH_RC" -eq 0 ] && ok "check passes when a fetch fails but the ref resolves locally" \
                     || bad "check refused a resolvable local ref after a failed fetch — $FETCH_OUT"
fetch_prov start
[ "$FETCH_RC" -eq 0 ] && ok "start AGREES with check on the failed-fetch config (no false pass)" \
                     || bad "start refused while check passed — the divergence is back: $FETCH_OUT"
fetch_prov apply
[ "$FETCH_RC" -eq 0 ] && ok "apply AGREES with check on the failed-fetch config" \
                     || bad "apply refused while check passed: $FETCH_OUT"

# ── (n) START's unattended cache prune must not delete a live worker's venv ──────────────────────
# The guard only checked the CONTROLLER session, while orch-loop.sh spawns workers into their own
# detached sessions and `stop` kills only the controller — so a `merge-*` worker can still be running
# when `start` runs, and `cmd_prune --caches` would delete the `.venv` under it.
say_case "start does not auto-prune caches while workers may be live (#1745, #2210)"
# ⛔ THE MARKER MOVED OFF `.venv` (agent-infra#1932). A per-worktree `.venv` is no longer swept blindly
# by this path at all — its only deleter is reap-lane-venvs.sh, which needs proof that no lane is alive
# — so "the venv survived" can no longer distinguish "the guard held" from "the sweep never ran".
# `node_modules` is still in the blind sweep and is the same hazard (a live dev server holds it), so
# it is the non-vacuity marker: it must be PRUNED only when no worker session is live. The `.venv`
# arms stay as the #1932 assertion — it survives in BOTH cases.
PH="$(cat "$P/home/.harness-path" 2>/dev/null)"
mkdir -p "$P/repo/.venv" "$P/repo/node_modules"; printf 'x\n' > "$P/repo/.venv/marker"
PROV_TMUX_SESSIONS='merge-42: 1 windows (created Thu Oct 15 21:00:00 2026) (group merge-42)' \
  PPATH="$P/prunebin" prov start
[ -d "$P/repo/node_modules" ] && ok "start did NOT prune caches while a worker session is live" \
                             || bad "start pruned a LIVE worker's cache (the unattended path)"
[ -d "$P/repo/.venv" ] && ok "the lane's .venv survived (it is not this sweep's to delete, #1932)" \
                       || bad "start deleted a .venv — the blind sweep is back"
case "$PROV_OUT" in
  *"workers may still be running"*) ok "the unattended path said WHY it stood down" ;;
  *) bad "the stand-down is unexplained — $PROV_OUT" ;;
esac
unset PROV_TMUX_SESSIONS
rm -rf "$P/repo/.venv" "$P/repo/node_modules"; mkdir -p "$P/repo/.venv" "$P/repo/node_modules"
printf 'x\n' > "$P/repo/.venv/marker"
PPATH="$P/prunebin" prov start
[ -d "$P/repo/node_modules" ] && bad "start did not prune even with no worker running (the arm is vacuous)" \
                             || ok "start still auto-prunes caches when no worker session is live (non-vacuous)"
[ -d "$P/repo/.venv" ] && ok "the main checkout's .venv is KEPT by the unattended path too" \
                       || bad "the unattended path deleted a .venv"
case "$PROV_OUT" in
  *KEEP*) ok "the venv decision was REPORTED, not a silent non-delete" ;;
  *) bad "no KEEP line about the venv — the decision is invisible" ;;
esac
# ⛔ NON-VACUOUS for the pipefail hazard: the guard was `tmux ls | grep -qE`, and an early exit down a
# pipe lets the producer take SIGPIPE — under `set -o pipefail` a MATCH then reads as no match, so the
# unattended prune deleted a LIVE worker's .venv. A one-line stub cannot show it (it fits in the pipe
# buffer), so this stub STREAMS: a match first, then far more than 64 KiB.
rm -rf "$P/repo/.venv" "$P/repo/node_modules"; mkdir -p "$P/repo/.venv" "$P/repo/node_modules"
printf 'x\n' > "$P/repo/.venv/marker"
PROV_TMUX_STREAM=1 PPATH="$P/prunebin" prov start
[ -d "$P/repo/node_modules" ] && ok "start does NOT auto-prune when the worker listing STREAMS (no '| grep -q' SIGPIPE fail-open)" \
                             || bad "start pruned a LIVE worker's cache — 'tmux ls | grep -q' took SIGPIPE and read a MATCH as no match"
unset PROV_TMUX_STREAM
# ⛔ THE ARM THAT DISCRIMINATES CENSUS FROM TMUX (review cycle 2, agent-infra#2210): a worker that
# exists ONLY as a durable terminal, with the tmux listing EMPTY — the shape every cmux-ANSWERING
# cell is in (a cell whose guest cmux cannot answer runs tmux sessions instead, #2210, which the two
# PROV_TMUX_ arms above cover). The
# pre-fix guard (`tmux ls | grep -cE '^(lane|fix|merge)-'`) sees nothing here and prunes a live
# lane's caches; reverting the fix must red THIS arm, which is why it is separate from the tmux one.
rm -rf "$P/repo/node_modules"; mkdir -p "$P/repo/node_modules"
PROV_CMUX_TREE='{"workspaces":[{"id":"ws_l9","name":"wt-lane-9"}],"screens":[{"id":"s9","workspace_id":"ws_l9","layout":{"root":{"tab_ids":["t9"]}}}],"tabs":[{"id":"t9","content_id":"term_l9"}],"terminals":[{"id":"term_l9","running":true}]}' \
  PPATH="$P/prunebin" prov start
[ -d "$P/repo/node_modules" ] && ok "start does NOT prune while a worker exists only as a DURABLE TERMINAL (a cell's shape)" \
                             || bad "start pruned caches under a live durable-terminal lane — the census still reads tmux"
case "$PROV_OUT" in
  *"workers may still be running"*) ok "…and says so (the stand-down is not silent)" ;;
  *) bad "the durable-terminal stand-down is unexplained — $PROV_OUT" ;;
esac
PPATH=""

# ── 10) PRUNE: the destructive verb (agent-infra#1745) ─────────────────────────────────────────────
# `prune` owns every `rm -rf` in this file and had NO test at all. Two guards had none either: (i) the
# cache sweep must reach LINKED worktrees — the incident's single largest consumer was a 5.6G `.venv`
# in ONE linked worktree, and a quoted command substitution collapsed the list into one word so only
# the main checkout was ever swept; (ii) `--scratch` must never delete a REGISTERED worktree (source
# that may hold unmerged work).
say_case "prune reclaims caches in LINKED worktrees and protects registered worktrees (#1745)"
R="$T/prune"; mkdir -p "$R/home" "$R/scratch"
# The reaper is resolved as `$HARNESS/../reap-lane-venvs.sh`; HARNESS is `$R/repo` in this section, so
# the shipped script goes one level up — the fixture's shape of "the cell's agent-infra checkout".
cp "$HERE/reap-lane-venvs.sh" "$R/reap-lane-venvs.sh"
ai_init_repo "$R/repo"
git -C "$R/repo" worktree add -q --detach "$R/repo-wt" HEAD
PR_OUT=''; PR_RC=0
prunesup() {
  PR_OUT="$(CELL_HOME="$R/home" ENV_FILE="$R/keys.env" SESSION="ai1745-prune-$$" \
            O="$R/o" REPO="$R/repo" HARNESS_REPO="$R/repo" HARNESS_FETCH=0 HARNESS="$R/repo" \
            SCRATCH_ROOT="$R/scratch" HARNESS_PIN_DIR="$R/pin" HARNESS_PIN_FILE="$R/home/.harness-path" \
            REAP_VENV_MIN_AGE_SECONDS="${PRUNE_VENV_MIN_AGE:-1800}" \
            PIN_PROC_ROOT="${PRUNE_PROC_ROOT:-/proc}" \
            bash "$SUP" prune "$@" 2>&1)"
  PR_RC=$?
}
mkdir -p "$R/repo/.venv" "$R/repo-wt/.venv" "$R/repo-wt/node_modules" "$R/repo-wt/.pytest_cache" "$R/repo-wt/sub/__pycache__"
printf 'x\n' > "$R/repo/.venv/marker"; printf 'x\n' > "$R/repo-wt/.venv/marker"
printf 'x\n' > "$R/repo-wt/sub/__pycache__/x.pyc"
prunesup --caches
# ⛔ THE `.venv` ASSERTIONS ARE INVERTED ON PURPOSE (agent-infra#1932). This sweep used to `rm -rf` a
# `.venv` at every worktree root with no idea whether its lane was alive, and THIS SUITE PINNED THAT
# BEHAVIOUR (including the main checkout's env) — i.e. the suite was the guard on the defect. A fresh
# `.venv` (mtime = now) is now kept by the age floor, and the main checkout is never a lane's.
[ -e "$R/repo-wt/.venv" ] && ok "a freshly synced lane .venv SURVIVES prune --caches (age floor, #1932)" \
                          || bad "prune --caches deleted a lane's freshly synced .venv — the blind sweep is back"
case "$PR_OUT" in
  *too-recent*|*KEEP*) ok "the keep is REPORTED with its reason (not a silent skip)" ;;
  *) bad "no keep/too-recent line in the prune output — the decision is invisible" ;;
esac
[ -e "$R/repo/.venv" ] && ok "the MAIN checkout's .venv is never a lane's, so it survives" \
                       || bad "prune deleted the main checkout's .venv"
[ -e "$R/repo-wt/node_modules" ] && bad "linked-worktree node_modules survived" || ok "linked-worktree node_modules reclaimed"
[ -e "$R/repo-wt/.pytest_cache" ] && bad "linked-worktree .pytest_cache survived" || ok "linked-worktree .pytest_cache reclaimed"
[ -e "$R/repo-wt/sub/__pycache__" ] && bad "linked-worktree __pycache__ survived" || ok "linked-worktree __pycache__ reclaimed"
# The POSITIVE arm: with the age floor lifted, the SAME env IS reclaimed through the delegated reaper —
# so the two arms above prove a decision, not a sweep that never reaches `.venv` at all.
rm -rf "$R/repo-wt/.venv"; mkdir -p "$R/repo-wt/.venv"; printf 'x\n' > "$R/repo-wt/.venv/marker"
PRUNE_VENV_MIN_AGE=0 prunesup --caches
[ -e "$R/repo-wt/.venv" ] && bad "prune --caches did not reclaim a provably-dead lane's .venv (the delegation is dead)" \
                          || ok "prune --caches reclaims a lane .venv once the reaper can prove it is dead"

# ⛔ THE CALLER'S PER-ROOT EXCLUSION (agent-infra#2573). The doctor's hygiene role proves, per worktree
# root, whether a LIVE process has a cwd inside it, and excludes exactly those so the rest can still be
# swept on the busiest box. The verb must therefore honour the exclusion — and it must stay an
# EXCLUSION: every root the caller does NOT name (here the main checkout; in production $HARNESS_REPO's
# worktrees, which the doctor cannot even enumerate) keeps its coverage. Both directions, one arm.
mkdir -p "$R/repo-wt/node_modules" "$R/repo/.pytest_cache"
printf 'x\n' > "$R/repo-wt/node_modules/marker"; printf 'x\n' > "$R/repo/.pytest_cache/marker"
prunesup --caches --exclude-root="$R/repo-wt"
[ -e "$R/repo-wt/node_modules" ] && ok "prune --exclude-root: the EXCLUDED root keeps its caches (a live process holds it)" \
                                 || bad "prune --exclude-root swept a root it was told to spare"
[ -e "$R/repo/.pytest_cache" ] && bad "prune --exclude-root: a root the caller did NOT exclude was left unswept (an exclusion list must not narrow coverage)" \
                               || ok "prune --exclude-root: a root the caller did NOT name is still swept (exclusion, never inclusion)"
R_WT_REAL="$(cd "$R/repo-wt" 2>/dev/null && pwd -P)"
if [ -n "$R_WT_REAL" ]; then
  case "$PR_OUT" in
    *"NOT swept at $R_WT_REAL"*) ok "prune --exclude-root: the skip is REPORTED by path, never silent" ;;
    *) bad "prune --exclude-root: the excluded root was skipped without saying so — $PR_OUT" ;;
  esac
else
  bad "prune --exclude-root: could not resolve canonical path of $R/repo-wt"
fi
# A ROOT CAN BE THE MAIN CHECKOUT, and the cache loop reaches it through a SECOND call site (the
# `sweep_root_caches "$r"` line). Excluding only the linked-worktree loop would leave that one armed.
mkdir -p "$R/repo/node_modules"; printf 'x\n' > "$R/repo/node_modules/marker"
prunesup --caches --exclude-root="$R/repo"
[ -e "$R/repo/node_modules" ] && ok "prune --exclude-root: the MAIN checkout root is spared when it is the excluded one" \
                             || bad "prune --exclude-root: the main checkout's own root was swept despite the exclusion"
# A path that no longer exists cannot be held by a live process (and `sweep_root_caches` skips a missing
# root anyway), so a stale exclusion must not silently disable the sweep.
mkdir -p "$R/repo/node_modules"; printf 'x\n' > "$R/repo/node_modules/marker"
prunesup --caches --exclude-root="$R/gone-root"
[ -e "$R/repo/node_modules" ] && bad "prune --exclude-root: a vanished exclusion path disabled the sweep (it spared a root nothing holds)" \
                             || ok "prune --exclude-root: an exclusion path that no longer exists does not stop the sweep"
# ⛔ THE DECISIVE CASE (agent-infra#2573 review, P1): the caller excludes the PARENT root, which is
# exactly what the doctor does when the cwd census finds a live process anywhere under the repo (the
# fleet layout: every lane worktree is `<repo>/.worktrees/<lane>`). A prefix match on the DESCENDANT
# side then skips every worktree under it — all lanes spared, while the caller reports "swept N idle
# root(s)". Restoring `case "$root" in "$cand"/*` reddens this arm.
git -C "$R/repo" worktree add -q --detach "$R/repo/.worktrees/laneC" HEAD 2>/dev/null || true
mkdir -p "$R/repo/.worktrees/laneC/node_modules" "$R/repo/node_modules"
printf 'x\n' > "$R/repo/.worktrees/laneC/node_modules/marker"
printf 'x\n' > "$R/repo/node_modules/marker"
prunesup --caches --exclude-root="$R/repo"
[ -e "$R/repo/.worktrees/laneC/node_modules" ] && bad "prune --exclude-root: an excluded PARENT spared every worktree UNDER it — one live lane disables the sweep (the #2573 clamp, one level down)" \
                                              || ok "prune --exclude-root: a worktree UNDER an excluded parent is still swept"
[ -e "$R/repo/node_modules" ] && ok "prune --exclude-root: the excluded parent's OWN root is still spared" \
                             || bad "prune --exclude-root: the excluded parent's own caches were swept"

# ⛔ ONE HELD ROOT MUST NOT SPARE ITS SIBLINGS (agent-infra#2573 review, P1). The fleet puts every lane
# worktree under `<repo>/.worktrees/<lane>`, so a prefix match in the WRONG direction — `case "$root" in
# "$cand"/*` — made ONE live lane exclude every sibling root, while the caller still reported "swept N
# idle root(s)": the same self-disable #2573 exists to remove, one level down. Two NESTED registered
# worktrees are the reproduction; restoring that arm reddens the two `ok`s below.
git -C "$R/repo" worktree add -q --detach "$R/repo/.worktrees/laneA" HEAD
git -C "$R/repo" worktree add -q --detach "$R/repo/.worktrees/laneB" HEAD
mkdir -p "$R/repo/.worktrees/laneA/node_modules" "$R/repo/.worktrees/laneB/node_modules" "$R/repo/node_modules"
printf 'x\n' > "$R/repo/.worktrees/laneA/node_modules/marker"
printf 'x\n' > "$R/repo/.worktrees/laneB/node_modules/marker"
printf 'x\n' > "$R/repo/node_modules/marker"
prunesup --caches --exclude-root="$R/repo/.worktrees/laneA"
[ -e "$R/repo/.worktrees/laneA/node_modules" ] && ok "prune --exclude-root: a NESTED held worktree keeps its caches" \
                                              || bad "prune --exclude-root: the nested excluded worktree was swept"
[ -e "$R/repo/.worktrees/laneB/node_modules" ] && bad "prune --exclude-root: one held worktree spared its SIBLING (the clamp is back, one level down)" \
                                              || ok "prune --exclude-root: a SIBLING of a held worktree is still swept (exclusion is per-root, not per-repo)"
[ -e "$R/repo/node_modules" ] && ok "prune --exclude-root: an ANCESTOR of a held root is spared too (its own find -maxdepth 5 recurses INTO it)" \
                             || bad "prune --exclude-root: the parent checkout was swept while a held worktree sat inside it"
# A RELATIVE exclusion would be resolved against whatever directory the caller happened to be in, so it
# is refused — a silent misresolution is a held root that gets swept.
prunesup --caches --exclude-root=relative/path
[ "$PR_RC" -ne 0 ] && case "$PR_OUT" in
  *"--exclude-root needs an ABSOLUTE path"*) ok "prune --exclude-root: a relative path is REFUSED (it would resolve against the caller's cwd)" ;;
  *) bad "prune --exclude-root: rc=$PR_RC but the refusal is not explained — $PR_OUT" ;;
esac || bad "prune --exclude-root: a relative exclusion path was accepted (rc=$PR_RC)"
# (ii) --scratch: a registered worktree is unmerged work and must survive; an unregistered old
# checkout is what the flag exists to reclaim.
git -C "$R/repo" worktree add -q --detach "$R/scratch/registered" HEAD
printf 'unmerged WIP\n' > "$R/scratch/registered/WIP.txt"
git init -q "$R/scratch/stale"
touch -t 202001010000 "$R/scratch/registered" "$R/scratch/stale"
prunesup --scratch=0
[ -e "$R/scratch/registered/WIP.txt" ] && ok "prune --scratch did NOT delete a REGISTERED worktree (unmerged work protected)" \
                                       || bad "prune --scratch DELETED a registered worktree — unmerged work lost"
[ -e "$R/scratch/stale" ] && bad "prune --scratch did not delete an old, unregistered scratch checkout" \
                          || ok "prune --scratch deleted an old, unregistered scratch checkout"

# ── (iii) the second review round: validated floor, atomic stamp, mirroring, per-commit pins ─────
say_case "review round: floor validation, atomic stamp, seeding mirror, per-commit pins (#1745)"

# ⛔ A non-numeric floor is refused at LOAD. `[ "$mb" -lt "$MIN_FREE_MB" ]` with a non-numeric value
# prints `integer expression expected` and evaluates FALSE — the branch is never taken, so the ONE
# check that exists because a full disk read healthy is silently disarmed.
FLOOR_OUT="$(CELL_HOME="$P/home" ENV_FILE="$P/keys.env" SESSION="ai1745-$$" O="$P/o" REPO="$P/repo" \
             HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS="$PH" MIN_FREE_MB=abc bash "$SUP" status 2>&1)"
FLOOR_RC=$?
[ "$FLOOR_RC" -ne 0 ] && ok "a non-numeric MIN_FREE_MB is refused at load, not silently ignored" \
                      || bad "a non-numeric MIN_FREE_MB was accepted — the floor would never fire"
case "$FLOOR_OUT" in
  *"MIN_FREE_MB must be"*) ok "the refusal names MIN_FREE_MB" ;;
  *) bad "the MIN_FREE_MB refusal is not explained — $FLOOR_OUT" ;;
esac

# ⛔ The stamp is written TEMP-THEN-RENAME. An in-place `cat >` truncates the real record FIRST, so an
# ENOSPC in that window (the exact condition this change exists for) destroys the one artifact that
# makes the surface checkable. Assert both halves: a usable record, and no staging file left behind.
PH="$P/div/scripts/orchestrator-harness"
prov apply
[ "$PROV_RC" -eq 0 ] && ok "apply records (fixture for the atomicity and mirror arms below)" \
                     || bad "apply failed: $PROV_OUT"
grep -q '"commit"' "$P/o/.agent-infra-stamp.json" 2>/dev/null \
  && ok "the stamp is present and carries a commit after apply" || bad "no usable stamp after apply"
[ -z "$(ls "$P/o"/.agent-infra-stamp.json.tmp-* 2>/dev/null)" ] \
  && ok "no staging file survives the stamp write (temp-then-rename, not truncate-in-place)" \
  || bad "a staging temp stamp was left on disk — the write is not atomic"
# The DISCRIMINATOR between a rename and an in-place rewrite is the inode: `mv -f` installs a NEW file,
# while `cat > "$STAMP"` reuses the existing one. Asserting only "no temp left + a valid stamp" is
# satisfied by BOTH, so it is decorative; this is the assertion a mutation back to `cat >` reddens.
INO_BEFORE="$(ls -i "$P/o/.agent-infra-stamp.json" 2>/dev/null | awk '{print $1}')"
prov apply >/dev/null 2>&1
INO_AFTER="$(ls -i "$P/o/.agent-infra-stamp.json" 2>/dev/null | awk '{print $1}')"
[ -n "$INO_BEFORE" ] && [ -n "$INO_AFTER" ] && [ "$INO_BEFORE" != "$INO_AFTER" ] \
  && ok "the record is REPLACED by rename (new inode), not rewritten in place — ENOSPC cannot truncate it" \
  || bad "the stamp kept inode '$INO_BEFORE' across an apply — it is rewritten in place, so an ENOSPC mid-write destroys it"

# ⛔ MIRRORING: orch-loop.sh/merge-one.sh invoke workers BY NAME from $O, so a worker RENAMED upstream
# would leave its old copy live in $O and still invocable while the record described the harness.
: > "$P/o/renamed-away-worker.sh"
prov apply
[ ! -e "$P/o/renamed-away-worker.sh" ] \
  && ok "seeding MIRRORS: a stale \$O worker the harness no longer ships is removed" \
  || bad "a stale worker stayed in \$O — it is still invocable by name"

# ⛔ PER-COMMIT PINS: create-new, never destroy-then-create. Pinning into ONE shared path meant `rm -rf`
# of the tree the cell was running from, with the replacement created only afterwards — a crash in that
# window leaves the cell with NO harness and a controller that will not start.
case "$(cat "$P/home/.harness-path" 2>/dev/null)" in
  "$P/pin"/*/scripts/orchestrator-harness) ok "the pin lives at HARNESS_PIN_DIR/<commit> (create-new, not replace-in-place)" ;;
  *) bad "the pin is not per-commit: $(cat "$P/home/.harness-path" 2>/dev/null)" ;;
esac
RP_A="$(pinsha "$R/repo" 12)"; RP_B="$(pinsha "$R/repo" 8)"
mkdir -p "$R/pin/$RP_A/scripts/orchestrator-harness" "$R/pin/$RP_B/scripts/orchestrator-harness"
printf '%s\n' "$R/pin/$RP_B/scripts/orchestrator-harness" > "$R/home/.harness-path"
prunesup
[ ! -e "$R/pin/$RP_A" ] && ok "prune reclaims a SUPERSEDED harness pin (per-commit pinning would otherwise leak disk)" \
                        || bad "prune kept a superseded harness pin — the new pin scheme leaks disk"
# ⛔ HELD BY A LIVE PROCESS (measured 2026-11-02). A superseded pin is *superseded*, not *unheld*: a
# controller was executing its `orch-loop.sh` from an open fd when this arm `rm -rf`'d the tree 2 h 32
# min into its run, leaving a live service on an unlinked inode (`links=0`). Both hold shapes are
# asserted — a cwd INSIDE the tree, and an OPEN FD into it with the holder's cwd elsewhere (the fd-255
# shape) — because `pgrep -f <path>` sees neither, and a directory's link count sees neither either.
# ⛔ THE FIXTURE IS A CONTROLLED PROC ROOT, NOT THE HOST'S. Grading the host made these arms red on any
# box without /proc (macOS — a platform this script runs on) and racy on any box with one. A fake
# `<pid>/{cwd,exe,fd/N,cmdline}` tree drives the same code path deterministically, on every platform.
PR_PROC="$R/proc-pin"; mkdir -p "$PR_PROC/4242/fd" "$R/neutral"
printf 'bash\0%s\0' "$R/neutral" > "$PR_PROC/4242/cmdline"
ln -sfn "$R/neutral" "$PR_PROC/4242/cwd"; ln -sfn /bin/bash "$PR_PROC/4242/exe"
ln -sfn "$R/neutral/f" "$PR_PROC/4242/fd/3"; : > "$R/neutral/f"
PRUNE_PROC_ROOT="$PR_PROC"
pin_held_case() { PRUNE_PROC_ROOT="$PR_PROC" prunesup; }

mkdir -p "$R/pin/$RP_A/scripts/orchestrator-harness"
ln -sfn "$R/pin/$RP_A" "$PR_PROC/4242/cwd"          # the holder SITS in the tree
pin_held_case
[ -d "$R/pin/$RP_A" ] && ok "prune PRESERVES a superseded pin whose CWD a live process holds" \
                      || bad "prune deleted a superseded pin a live process was sitting in — the 2026-11-02 shape"
case "$PR_OUT" in
  *"PRESERVED($R/pin/$RP_A, held-by-cwd:4242)"*) ok "the keep is NAMED with the holding pid (PRESERVED(<tree>, held-by-cwd:<pid>))" ;;
  *) bad "the preserved pin was not named with its holding pid: $PR_OUT" ;;
esac
ln -sfn "$R/neutral" "$PR_PROC/4242/cwd"            # cwd elsewhere…
ln -sfn "$R/pin/$RP_A/scripts/orchestrator-harness" "$PR_PROC/4242/fd/9"   # …an OPEN FD into the tree
pin_held_case
[ -d "$R/pin/$RP_A" ] && ok "prune PRESERVES a superseded pin held ONLY by an open FD (the fd-255 shape; pgrep cannot see it)" \
                      || bad "prune deleted a superseded pin held on an open fd — the exact 2026-11-02 defect"
case "$PR_OUT" in
  *"PRESERVED($R/pin/$RP_A, held-by-fd:4242)"*) ok "the fd keep says held-by-fd:<pid> — the next reader can see WHY the tree was kept" ;;
  *) bad "the fd-held pin was not reported as held-by-fd: $PR_OUT" ;;
esac
# THE ARGV SPELLINGS. A controller can be named by an `=`-attached absolute path with its cwd and fds
# elsewhere (`--repo=/abs/tree`); a `/*` test alone missed that shape and a tree was reaped behind it.
rm -f "$PR_PROC/4242/fd/9"; ln -sfn "$R/neutral/f" "$PR_PROC/4242/fd/9"
printf 'bash\0-c\0sleep 9\0--repo=%s\0' "$R/pin/$RP_A" > "$PR_PROC/4242/cmdline"
pin_held_case
[ -d "$R/pin/$RP_A" ] && ok "prune PRESERVES a pin a live process NAMES in argv as --repo=<tree> (the =-attached spelling)" \
                      || bad "an =-attached argv witness did not hold the tree — that spelling deletes live work"
printf 'bash\0%s\0' "$R/neutral" > "$PR_PROC/4242/cmdline"
# …and the sweep still WORKS once nothing holds it: the guard must not be a blanket refusal.
pin_held_case
[ ! -e "$R/pin/$RP_A" ] && ok "with the holders released, the SAME superseded pin is reclaimed (the guard is a check, not a wall)" \
                        || bad "the guard false-blocked its own reclaim — a superseded pin is now permanent"
mkdir -p "$R/pin/$RP_A/scripts/orchestrator-harness"
# ⛔ THE OTHER DIRECTION: a holder of the PARENT must NOT block, or one idle shell anywhere above the pin
# root would pin every superseded tree forever (the #2573 direction, on this arm).
ln -sfn "$R/pin" "$PR_PROC/4242/cwd"
pin_held_case
[ ! -e "$R/pin/$RP_A" ] && ok "a holder of the PARENT (the pin root) does not block the reclaim — the match is one-directional" \
                        || bad "a parent-directory holder kept a superseded pin alive — the match runs the wrong way"
ln -sfn "$R/neutral" "$PR_PROC/4242/cwd"
# ⛔ FAIL-CLOSED, DRIVEN: an unreadable census must PRESERVE and NAME, never delete. Without this seam the
# check-unavailable arm is undrivable, so a regression turning it into "unheld" would redden nothing.
mkdir -p "$R/pin/$RP_A/scripts/orchestrator-harness"
PIN_CENSUS_UNAVAILABLE=1 PRUNE_PROC_ROOT="$PR_PROC" prunesup
[ -d "$R/pin/$RP_A" ] && ok "an UNREADABLE process census PRESERVES the pin (cannot-verify is never a licence to delete)" \
                      || bad "the pin was reclaimed with no census at all — fail-OPEN on the one path that rm -rf's"
case "$PR_OUT" in
  *"PRESERVED($R/pin/$RP_A, check-unavailable:"*) ok "the fail-closed keep SAYS check-unavailable:<what>" ;;
  *) bad "the fail-closed keep was not named check-unavailable — an operator cannot see why the pin survived" ;;
esac
rm -rf "$R/pin/$RP_A"
# ⛔ AN ARGV-ONLY CENSUS IS NOT A CENSUS. Measured in review: with the `readlink` probe broken, the argv
# rows alone still satisfied "a real census", the disclosure looked identical to the healthy case, and
# the sweep deleted a tree a live process was sitting in — argv can NEVER show an fd holder. A proc root
# that yields only argv rows must therefore PRESERVE, not report "provably unheld".
mkdir -p "$R/pin/$RP_A/scripts/orchestrator-harness" "$R/proc-argonly/9/fd"
printf 'bash\0%s\0' "$R/pin/$RP_A" > "$R/proc-argonly/9/cmdline"
PRUNE_PROC_ROOT="$R/proc-argonly" prunesup
[ -d "$R/pin/$RP_A" ] && ok "an ARGV-ONLY census (no cwd/exe/fd row) PRESERVES the pin — it cannot see an fd holder" \
                      || bad "an argv-only census deleted the tree — the exact review-found fail-open"
case "$PR_OUT" in
  *"check-unavailable:no cwd/exe/fd row"*) ok "the argv-only keep names WHY it could not verify" ;;
  *) bad "the argv-only keep was not explained: $PR_OUT" ;;
esac
rm -rf "$R/pin/$RP_A"
PRUNE_PROC_ROOT=""   # back to the host for the remaining arms
[ -d "$R/pin/$RP_B" ] && ok "prune KEEPS the ACTIVE harness pin" \
                      || bad "prune deleted the ACTIVE pin — the cell no longer has its harness"
# An empty pin file means "which pin is live" is NOT KNOWN: an unknown is an abstention, not a licence.
: > "$R/home/.harness-path"
prunesup
[ -d "$R/pin/$RP_B" ] && ok "an UNKNOWN active pin is an abstention — no pin is deleted" \
                      || bad "prune deleted a pin while it could not tell which one is active"

# ⛔ A linked worktree under $SCRATCH_ROOT has a `.git` FILE, not a directory, and is checked-out source
# that may hold unmerged work — never scratch, even when $REPO/$HARNESS_REPO do not register it.
mkdir -p "$R/scratch/linkedwt"
printf 'gitdir: /nowhere\n' > "$R/scratch/linkedwt/.git"
touch -t 202001010000 "$R/scratch/linkedwt"
prunesup --scratch=0
[ -d "$R/scratch/linkedwt" ] && ok "prune --scratch SPARES a linked worktree (\$SCRATCH_ROOT/.git is a FILE — unmerged work)" \
                             || bad "prune --scratch deleted a linked worktree — unmerged work lost"

# ── 11) THE FOUR FAIL-OPENS A FRESH-CONTEXT REVIEW FOUND IN THE SHIPPED CHANGE (#1745) ─────────
# Each was reproduced against the committed artifact, fixed, and pinned by the test that would have
# caught it. All four share one shape: a cannot-verify read as safe, or a guard that already existed
# and was not called. Each test is non-vacuous — the mutation that reverts its fix reddens it.
say_case "prune's rm -rf and the HARNESS resolution: the review-found fail-opens (#1745)"

# (a) `prune` — the verb `cmd_start` runs UNATTENDED — `rm -rf`'d every subdirectory of
# $HARNESS_PIN_DIR with NO validation at all, while `harness_apply` guarded the same shape of delete
# with `assert_pin_dir_safe`. `HARNESS_PIN_DIR=$CELL_HOME` therefore deleted the cell home's own
# state directory before the guard in `apply` could ever fire.
U="$T/unsafe"; UP="$(pinsha "$AI" 12)"
mkdir -p "$U/home/orchestrator/state" "$U/pin/$UP/scripts/orchestrator-harness"
printf 'SECRET\n' > "$U/home/keys.env"
printf '%s\n' "$U/pin/$UP/scripts/orchestrator-harness" > "$U/home/.harness-path"
U_OUT=''; U_RC=0
unsafe_prune() { # $1 = HARNESS_PIN_DIR
  U_OUT="$(CELL_HOME="$U/home" ENV_FILE="$U/home/keys.env" SESSION="ai1745-unprune-$$" \
            O="$U/home/orchestrator" REPO="$U/not-a-repo" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
            HARNESS="$U/not-a-repo" SCRATCH_ROOT="$U/scratch" HARNESS_PIN_DIR="$1" \
            HARNESS_PIN_FILE="$U/home/.harness-path" bash "$SUP" prune --caches 2>&1)"
  U_RC=$?
}
unsafe_prune "$U/home"
[ "$U_RC" -ne 0 ] && ok "prune REFUSES a HARNESS_PIN_DIR that CONTAINS the cell home" \
                  || bad "prune accepted a pin dir over the cell home — $U_OUT"
[ -d "$U/home/orchestrator/state" ] && ok "the cell home's state dir SURVIVED the refused prune (no rm -rf)" \
                                    || bad "prune DELETED the cell home's subdirs — SILENT DESTRUCTION"
unsafe_prune "$U/pin"
[ "$U_RC" -eq 0 ] && ok "prune still reclaims pins under a VALID pin root (the guard is not a blanket refusal)" \
                  || bad "prune false-blocked its OWN pin root — $U_OUT"

# (b) The LEGACY FLAT PIN: $HARNESS_PIN_DIR IS the worktree, so `"$root"/*/` enumerates the harness's
# OWN source directories. (This test also pins the path normalization: the fixture path carries the
# macOS `//` that made a literal `grep -qxF` answer "not mine" — a false need to reclaim.)
say_case "prune never reclaims the subdirectories of a flat (worktree-root) pin (#1745)"
ai_worktree "$U/flat"
mkdir -p "$U/flat/keeper"
unsafe_prune "$U/flat"
[ "$U_RC" -eq 0 ] && ok "prune ACCEPTS a flat pin as a valid root (no false block on its own worktree)" \
                  || bad "prune refused a linked worktree pin root — $U_OUT"
[ -d "$U/flat/keeper" ] && ok "prune SPARED the flat pin's own directories (the root IS the live worktree)" \
                        || bad "prune deleted the LIVE flat pin's directories — the harness it is running from"

# (c) A bare `git worktree prune` (no path filter) deregisters EVERY record whose directory is
# missing, unrelated siblings included — a call this file itself bans ~500 lines above (#1141).
say_case "prune does not deregister a worktree whose directory is gone (#1141)"
W="$R/wt-stale"; git -C "$R/repo" worktree add -q --detach "$W" HEAD
rm -rf "$W"
B="$(git -C "$R/repo" worktree list --porcelain | grep -c '^worktree ')"
prunesup --caches
A="$(git -C "$R/repo" worktree list --porcelain | grep -c '^worktree ')"
{ [ ! -d "$W" ] && [ "$B" -ge 2 ]; } && ok "fixture: a worktree IS registered while its directory is missing" \
                                   || bad "fixture broken: no missing-directory worktree to prune ($B registered)"
[ "$A" = "$B" ] && ok "prune left an unrelated missing-directory worktree REGISTERED (no bare 'git worktree prune')" \
               || bad "prune deregistered a worktree it does not own ($B -> $A) — a detached worktree's admin HEAD is its last durable handle"

# (d) The HARNESS resolution order. `check` is what an operator runs to ask "which commit would this
# cell run?"; it must read the path `apply` RECORDED, not a sibling that happens to sit next to the
# script. A default assigned at the top made every `[ -z "$HARNESS" ]` fallback dead, so a fresh
# `check` judged one tree while `start` would seed another — the exact divergence #1745 is about.
say_case "with HARNESS unset, check resolves the RECORDED pin, not the script sibling (#1745)"
D2="$T/pinresolve"; mkdir -p "$D2/home" "$D2/repo"
printf '%s\n' "$D2/gone-pin/scripts/orchestrator-harness" > "$D2/home/.harness-path"
D2_OUT=''; D2_RC=0
D2_OUT="$(env -u HARNESS CELL_HOME="$D2/home" ENV_FILE="$D2/keys.env" SESSION="ai1745-pinres-$$" \
          O="$D2/o" REPO="$D2/repo" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF=origin/main \
          HARNESS_PIN_DIR="$D2/pin" HARNESS_PIN_FILE="$D2/home/.harness-path" \
          MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
          bash "$SUP" check 2>&1)"; D2_RC=$?
[ "$D2_RC" -ne 0 ] && ok "check REFUSED: it looked at the RECORDED pin (absent), not the sibling harness" \
                   || bad "check silently fell back to the sibling harness while the record named a pin — $D2_OUT"
case "$D2_OUT" in
  *"$D2/gone-pin"*) ok "check names the PINNED path it could not find (the record is the source of truth)" ;;
  *) bad "check's failure does not name the recorded pin — $D2_OUT" ;;
esac
# The remedy must match the reason. For a STALE RECORD, "clone the repo first" is the one action that
# cannot help (the pin became authoritative, so this state is reachable where a sibling used to mask it).
case "$D2_OUT" in
  *"RECORDED in"*) ok "check prescribes apply for a stale RECORD, not 'clone the repo first'" ;;
  *) bad "check's stale-pin refusal names the wrong remedy — $D2_OUT" ;;
esac

# (e) `git status` that CANNOT run is cannot-verify, never "clean": the recorded commit would then
# describe bytes nobody verified (the likeliest trigger is the full disk this change exists for).
say_case "check refuses when the harness worktree's cleanliness CANNOT be verified (#1745)"
E="$T/cannotverify"; mkdir -p "$E/home" "$E/o"
seed_provider_store "$E/home"
ai_init_repo "$E/repo"
ai_worktree "$E/h"
cp "$E/h/scripts/orchestrator-harness"/*.sh "$E/o/"   # seed $O so cmd_check reaches the provenance gate
printf 'garbage-not-an-index' > "$(git -C "$E/h" rev-parse --git-path index)"
if git -C "$E/h" status --porcelain >/dev/null 2>&1; then
  bad "fixture broken: 'git status' still succeeded on a corrupt index"
else
  ok "fixture: 'git status' CANNOT run (corrupt index) while 'rev-parse HEAD' still can"
fi
E_OUT=''; E_RC=0
E_OUT="$(PATH="$P/bin:$PATH" CELL_HOME="$E/home" ENV_FILE="$E/keys.env" SESSION="ai1745-cv-$$" O="$E/o" REPO="$E/repo" \
         HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF=origin/main HARNESS_PIN_DIR="$E/pin" \
         HARNESS_PIN_FILE="$E/home/.harness-path" HARNESS="$E/h/scripts/orchestrator-harness" \
         MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
         bash "$SUP" check 2>&1)"; E_RC=$?
[ "$E_RC" -ne 0 ] && ok "check REFUSED a harness whose cleanliness cannot be verified" \
                  || bad "check PASSED a harness whose 'git status' cannot run — cannot-verify read as clean: $E_OUT"
case "$E_OUT" in
  *"cannot verify"*) ok "check names the cannot-verify state instead of implying clean" ;;
  *) bad "check's refusal does not name the cannot-verify state — $E_OUT" ;;
esac

# (f) A symlinked (or `//`-carrying) SCRATCH_ROOT made `registered_worktree`'s LITERAL compare answer
# "not one of ours" for the cell's OWN checkout, so `prune --scratch` `rm -rf`'d the main worktree and
# the unmerged work in it. On macOS this is the DEFAULT (SCRATCH_ROOT=/tmp is a symlink to
# /private/tmp), so the guard was decorative — the same defect this commit fixed in `linked_worktree_of`.
say_case "prune --scratch spares the main checkout under a symlinked SCRATCH_ROOT (#1745)"
S="$T/scratchlink"; mkdir -p "$S/real"
ai_init_repo "$S/real/mainrepo"
git -C "$S/real/mainrepo" commit -q --allow-empty -m unpushed
ln -s "$S/real" "$S/link"
touch -t 202001010000 "$S/real/mainrepo"
SL_OUT=''
SL_OUT="$(CELL_HOME="$R/home" ENV_FILE="$R/keys.env" SESSION="ai1745-sl-$$" O="$R/o" \
          REPO="$S/link/mainrepo" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS="$R/repo" \
          SCRATCH_ROOT="$S/link" HARNESS_PIN_DIR="$R/pin" HARNESS_PIN_FILE="$R/home/.harness-path" \
          bash "$SUP" prune --scratch=0 2>&1)"
[ -d "$S/real/mainrepo/.git" ] && ok "prune --scratch SPARED the main checkout reached through a SYMLINKED SCRATCH_ROOT" \
                              || bad "prune --scratch DELETED the cell's own checkout, unmerged work and all: $SL_OUT"

# (g) ⛔ NOT TESTED HERE, FILED INSTEAD: when the ref has not moved and the pin's tree is dirty,
# `harness_apply`'s ELSE branch computes `dir` = the LIVE pin path and does `worktree remove --force`
# then `worktree add` on the identical path — the destroy-then-create the comment above it says
# per-commit pinning eliminated, so a crash (ENOSPC, the condition the comment names) in that window
# leaves the cell with no harness. A refusal was tried and REVERTED: it broke the documented and
# separately tested self-repair (`apply` must mend a dirty pin). The real fix is create-before-remove
# (build the replacement at a temp path, then swap), which is a change to the pinning scheme and is
# tracked as a follow-up rather than improvised under this merge.

# (h) `prune` reclaimed a superseded pin with `rm -rf` ONLY, leaving a phantom `worktree list` entry
# and its admin dir behind — one per pin, forever, on the verb that exists to stop a disk leak.
say_case "prune DEREGISTERS a superseded pin (no phantom worktree records) (#1745)"
D="$T/deregpins"; mkdir -p "$D/home" "$D/pin"
DP_A="$(pinsha "$AI" 12)"; DP_B="$(pinsha "$AI" 8)"
git -C "$AI" worktree add -q --detach "$D/pin/$DP_A" origin/main
git -C "$AI" worktree add -q --detach "$D/pin/$DP_B" origin/main
printf '%s\n' "$D/pin/$DP_B/scripts/orchestrator-harness" > "$D/home/.harness-path"
BC="$(git -C "$AI" worktree list --porcelain | grep -c '^worktree ')"
CELL_HOME="$D/home" ENV_FILE="$D/keys.env" SESSION="ai1745-dereg-$$" O="$D/o" REPO="$D/repo" \
  HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS="$D/pin/$DP_B/scripts/orchestrator-harness" \
  HARNESS_PIN_DIR="$D/pin" HARNESS_PIN_FILE="$D/home/.harness-path" bash "$SUP" prune --caches >/dev/null 2>&1
AC="$(git -C "$AI" worktree list --porcelain | grep -c '^worktree ')"
[ ! -e "$D/pin/$DP_A" ] && ok "prune reclaimed the superseded pin's directory" \
                          || bad "prune kept the superseded pin on disk"
[ "$AC" = "$((BC - 1))" ] && ok "prune DEREGISTERED the reclaimed pin (no phantom worktree record, no admin-dir leak)" \
                            || bad "prune left a phantom worktree record: registrations $BC -> $AC (expected $((BC - 1)))"
[ -d "$D/pin/$DP_B" ] && ok "prune kept the ACTIVE pin on disk" \
                      || bad "prune deleted the ACTIVE pin"

# (i) A `case` allow-list of digits cannot see that `00`/`000` evaluate to zero (or that `010` is OCTAL
# 8 in arithmetic): the floor this line exists to make un-disarmable was still bypassable by spelling.
say_case "the disk floor cannot be disarmed by a spelling of zero (#1745)"
for v in 00 000 18446744073709551617; do
  MFM_OUT="$(MIN_FREE_MB="$v" CELL_HOME="$T/home" ENV_FILE="$T/keys.env" SESSION="ai1745-mfm-$$" \
             O="$T/o" REPO="$T/not-a-repo" bash "$SUP" status 2>&1)"
  case "$MFM_OUT" in
    *MIN_FREE_MB*) ok "MIN_FREE_MB=$v is REFUSED at load (a digits-only zero would disarm the floor)" ;;
    *) bad "MIN_FREE_MB=$v was ACCEPTED — the floor is disarmed: $MFM_OUT" ;;
  esac
done
MFM_OUT="$(MIN_FREE_MB=110 CELL_HOME="$T/home" ENV_FILE="$T/keys.env" SESSION="ai1745-mfm-$$" \
           O="$T/o" REPO="$T/not-a-repo" bash "$SUP" status 2>&1)"
case "$MFM_OUT" in
  *MIN_FREE_MB*) bad "MIN_FREE_MB=110 was refused at load — a legitimate decimal is a false block" ;;
  *) ok "MIN_FREE_MB=110 is read as DECIMAL 10 (not octal 8, not zero)" ;;
esac

# (j) `HARNESS_REPO` must never resolve to the PIN. A linked worktree's own toplevel IS the pin, so
# deriving it from `$HARNESS` (now the RECORDED pin) made the pin its own repo — `harness_apply` could
# then `worktree remove` the tree it was running from. Reachable whenever the script is invoked from
# outside any checkout, which is how a cell receives it.
say_case "HARNESS_REPO derives the MAIN worktree, never the pin (#1745)"
J="$T/standalone"; mkdir -p "$J/home" "$J/bin" "$J/pin" "$J/repo"
printf '#!/bin/bash\nexit 0\n' > "$J/bin/gh"; chmod +x "$J/bin/gh"
ai_init_repo "$J/repo"
cp "$SUP" "$J/cloud-cell-supervisor.sh"      # OUTSIDE any git checkout: candidate 1 cannot resolve
JOUT1="$(PATH="$J/bin:$PATH" CELL_HOME="$J/home" ENV_FILE="$J/keys.env" SESSION="ai1745-j1-$$" \
         O="$J/o" REPO="$J/repo" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF=origin/main \
         HARNESS_PIN_DIR="$J/pin" HARNESS_PIN_FILE="$J/home/.harness-path" \
         bash "$J/cloud-cell-supervisor.sh" apply 2>&1)"
[ -f "$J/home/.harness-path" ] && ok "fixture: the standalone copy pinned a harness" \
                              || bad "fixture: standalone apply did not pin — $JOUT1"
JOUT2="$(env -u HARNESS_REPO PATH="$J/bin:$PATH" CELL_HOME="$J/home" ENV_FILE="$J/keys.env" \
         SESSION="ai1745-j2-$$" O="$J/o" REPO="$J/repo" HARNESS_FETCH=0 HARNESS_REF=origin/main \
         HARNESS_PIN_DIR="$J/pin" HARNESS_PIN_FILE="$J/home/.harness-path" \
         bash "$J/cloud-cell-supervisor.sh" apply 2>&1)"
AI_REAL="$(cd "$AI" && pwd -P)"      # the script reports a `pwd -P`-normalised path (macOS /private)
case "$JOUT2" in
  *"in $AI_REAL"*) ok "HARNESS_REPO derived the MAIN worktree of the pin, not the pin itself" ;;
  *) bad "HARNESS_REPO did not derive the pin's main worktree (expected 'in $AI_REAL') — $JOUT2" ;;
esac

# (k) The active-pin guard consulted the pin FILE only, with a LITERAL compare. File and in-use
# harness can disagree (an explicit $HARNESS outranks the file; a respelled HARNESS_PIN_DIR changes
# one side's spelling), and in every such case `prune` — which `start` runs UNATTENDED, at low disk —
# reclaimed the tree the cell was running from.
say_case "prune never reclaims the IN-USE harness when the record disagrees (#1745)"
K="$T/pinmismatch"; mkdir -p "$K/home" "$K/pin"
KP_A="$(pinsha "$AI" 12)"; KP_B="$(pinsha "$AI" 8)"; KP_C="$(pinsha "$AI" 7)"
git -C "$AI" worktree add -q --detach "$K/pin/$KP_A" origin/main   # the RECORDED pin
for n in "$KP_B" "$KP_C"; do git -C "$AI" worktree add -q --detach "$K/pin/$n" origin/main; done
printf '%s\n' "$K/pin/$KP_A/scripts/orchestrator-harness" > "$K/home/.harness-path"
CELL_HOME="$K/home" ENV_FILE="$K/keys.env" SESSION="ai1745-k-$$" O="$K/o" REPO="$K/repo" \
  HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS="$K/pin/$KP_B/scripts/orchestrator-harness" \
  HARNESS_PIN_DIR="$K/pin" HARNESS_PIN_FILE="$K/home/.harness-path" bash "$SUP" prune --caches >/dev/null 2>&1
[ -d "$K/pin/$KP_B" ] && ok "prune SPARED the harness actually IN USE (\$HARNESS) while the record named another pin" \
                      || bad "prune DELETED the in-use harness because the record named a different pin — SILENT DESTRUCTION"
[ -d "$K/pin/$KP_A" ] && ok "prune kept the pin the RECORD names" \
                      || bad "prune reclaimed the pin the record names as active"
[ ! -e "$K/pin/$KP_C" ] && ok "prune still reclaimed a genuinely superseded pin (the guard is not a blanket refusal)" \
                        || bad "prune kept a genuinely superseded pin — the reclaim arm is now vacuous"
# ⚠️ Review round 4: repo-authority.sh is SOURCED by orch-loop.sh and merge-one.sh from $O
# (repo-authority.sh's own per-repo merge contract), so a cell whose $O lacks it dies `exit 78`
# on the FIRST cycle — but `check` used to certify it as "CELL CAN RUN A CONTROLLER". The file is
# a required worker for exactly the reason claims.sh already is; pin it.
say_case "check refuses a cell whose \$O lacks repo-authority.sh (review round 4)"
rm -f "$F/o/repo-authority.sh"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check: a missing repo-authority.sh refuses (the controller would die exit 78)" \
                   || bad "check: certified a cell whose \$O lacks repo-authority.sh"
case "$CC_OUT" in
  *"repo-authority.sh"*) ok "check: names the missing worker" ;;
  *) bad "check: does not name repo-authority.sh — output: $CC_OUT" ;;
esac
: > "$F/o/repo-authority.sh"  # restore the fixture for any later case
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check: passes again once repo-authority.sh is present" \
                   || bad "check: still refuses with the worker restored (rc=$CC_RC)"

# ⚠️ Review round 3 (#2040): repo-slug.sh is SOURCED by orch-loop.sh from $O — `exit 78` when the
# file is missing OR present-but-stale (no derive_or) — and refresh-candidates.sh refuses without it.
# A $O missing it is a KeepAlive crash loop, so `check`, the verb an operator runs BECAUSE the box
# looks stuck, must not certify it. Same class as repo-authority.sh above.
say_case "check refuses a cell whose \$O lacks repo-slug.sh (review round 3)"
rm -f "$F/o/repo-slug.sh"
cellcheck 0
[ "$CC_RC" -ne 0 ] && ok "check: a missing repo-slug.sh refuses (the controller would crash-loop)" \
                   || bad "check: certified a cell whose \$O lacks repo-slug.sh"
case "$CC_OUT" in
  *"repo-slug.sh"*) ok "check: names the missing helper" ;;
  *) bad "check: does not name repo-slug.sh — output: $CC_OUT" ;;
esac
: > "$F/o/repo-slug.sh"  # restore the fixture for any later case
cellcheck 0
[ "$CC_RC" -eq 0 ] && ok "check: passes again once repo-slug.sh is present" \
                   || bad "check: still refuses with the helper restored (rc=$CC_RC)"

# ── 12) THE QUEUE TARGET IS THE CHECKOUT (agent-infra#1901) ─────────────────────────────────────
# MEASURED 2026-10-15 on `pi-cell-2`, harness pin `a4a1249794e7`:
#
#     git -C /tmp/cell-ai remote get-url origin   ->  https://github.com/daniel-ospina/agent-infra.git
#     ls /tmp/cell-ai/pyproject.toml              ->  absent
#
# …while the controller's queue was TORTOISE (`OR` defaulted to `daniel-ospina/tortoise`), so a cell
# standing in an agent-infra tree named tortoise PRs. The candidate pre-flight is a Python/uv tool
# that must run INSIDE the target repo, so it was skipped and every candidate came back unqueryable:
# 2,641 `ABORT: none of the 6 candidate(s) … produced a usable verdict` lines in an 11,245-line log
# while the capacity line read `lanes=0/16 load=0/80` — the box EMPTY, not full. Nothing in the
# output said the pair was wrong, and the parked PRs were unreachable by that path.
#
# `REPO` (a path) and `OR` (an owner/repo) were two independent facts that nothing compared. These
# arms pin the three results of making them ONE fact: `OR` is DERIVED from the checkout's origin; an
# explicit `OR` is an override that must MATCH it; and a pair that cannot be READ is refused rather
# than blessed. Every refusal is asserted to name BOTH values (and the remote it read), because a
# refusal that does not say which repo the machine needs is not a provisioning instruction.
say_case "the queue target IS the checkout's remote (agent-infra#1901)"
Q="$T/queue"; mkdir -p "$Q/home" "$Q/bin"
seed_provider_store "$Q/home"
QH="$Q/harness"
ai_worktree "$Q/harness"
seed_site "$LINENO"; for f in $SEED_WORKERS; do : > "$Q/harness/$f"; done
write_doctor_stub "$Q/harness"
# The provisioning probe must answer rc=0 here: this section is about the PAIR, not about dispatch.
# It echoes the OR it was handed, so a probe run against the wrong queue could not pass silently.
cat > "$Q/harness/refresh-candidates.sh" <<'SH'
#!/bin/bash
echo "[refresh] check: stub probe REPO=${REPO:-} OR=${OR:-}"
exit 0
SH
chmod +x "$Q/harness/refresh-candidates.sh"
# #1717: `start` provisions the record step from the harness checkout and `cmd_check` refuses a cell
# without it (and its declared sibling), one directory up from the harness.
printf '#!/bin/bash\nexit 0\n' > "$Q/record-review.sh"; chmod +x "$Q/record-review.sh"
stub_recorder_libs "$Q"
stub_rail "$Q"   # #2176: the rail `start` provisions beside the recorder
git -C "$Q/harness" add -A
git -C "$Q/harness" commit -q -m "section 12 fixture harness"
Q_REF="$(git -C "$Q/harness" rev-parse HEAD)"
printf '#!/bin/bash\nexit 0\n' > "$Q/bin/gh"; chmod +x "$Q/bin/gh"
stub_missing "$Q/bin" pi
# A tmux double: `has-session` is false until `new-session` records one, and the session COMMAND is
# kept so the suite can assert WHICH queue the controller was actually handed — the delivery half.
# ⛔ `kill-session` AND `list-panes` ARE LOAD-BEARING, not decoration (review P2). Pre-fix this double
# fell through to `*) exit 0`, so `kill-session` was a NO-OP and `$S/up` survived ANY stop — which made
# the \"NOTHING LOST: the controller session was not killed\" rows pass on the pre-fix supervisor AND on
# every mutant of the diff, i.e. an assertion whose value could not vary. Every other tmux double in
# this suite implements `kill-session` statefully; this one now does too. `list-panes` prints the
# session's own pane command when the arm supplies one (`$S/pane`), which is what
# `session_names_own_state_dir` reads to PROVE a machine-scoped session name belongs to this state dir
# (#1856) — without it the peer-session arms below could not exist at all.
cat > "$Q/bin/tmux" <<'SH'
#!/bin/bash
S="${Q_STATE:?}"
printf '%s\n' "$*" >> "$S/argv"
case "${1:-}" in
  has-session) [ -f "$S/up" ] && exit 0; exit 1 ;;
  list-panes) [ -f "$S/pane" ] && cat "$S/pane"; exit 0 ;;
  new-session)
    sess=""; cmd=""
    while [ $# -gt 0 ]; do case "$1" in -d) shift ;; -s) sess="$2"; shift 2 ;; -c) shift 2 ;; *) cmd="$1"; shift ;; esac; done
    : > "$S/up"; printf '%s\n' "$cmd" > "$S/cmd"
    exit 0 ;;
  kill-session) rm -f "$S/up" "$S/pane"; exit 0 ;;
  ls) exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$Q/bin/tmux"
# Three checkouts: the two repos from the measured pair, and one with NO origin (cannot-verify).
ai_init_repo "$Q/tortoise-repo"
git -C "$Q/tortoise-repo" remote set-url origin https://github.com/daniel-ospina/tortoise.git
ai_init_repo "$Q/agent-repo"
git -C "$Q/agent-repo" remote set-url origin https://github.com/daniel-ospina/agent-infra.git
ai_init_repo "$Q/no-origin-repo"
git -C "$Q/no-origin-repo" remote remove origin

Q_OUT=''; Q_RC=0
# The ONE-LINE FIX the supervisor prints, spelled ONCE here so the assertion pins the exact command an
# operator is told to paste and the behavioural arm below runs it verbatim. ⛔ The prefix group is the
# point (review P1): a cell's `keys.env` carries the EXPORTED form (`export OR=…` per lane.sh, and
# `declare -x OR=…` is what `export -p > keys.env` writes per lane-env.sh), which a bare `^OR=` anchor
# matches NEITHER of — GNU sed then exits 0 having edited nothing and the operator loops back to the
# same refusal. Pinning this literal means a revert to `^OR=` reddens BOTH rows that read it.
Q_FIX_SED="sed -i -E '/^[[:space:]]*(export[[:space:]]+|declare[[:space:]]+-x[[:space:]]+)?OR[[:space:]]*=/d'"
qsup() { # <verb> <repo> <state dir> [VAR=value …]  ($OR is cleared unless the case sets it)
  local sub="$1" repo="$2" st="$3"; shift 3
  rm -rf "$st"; mkdir -p "$st"
  Q_OUT="$(env -u OR "$@" Q_STATE="$st" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" ENV_FILE="$Q/keys.env" \
           SESSION="ai1901-$$" O="$st/o" REPO="$repo" HARNESS="$Q/harness" HARNESS_REPO="$AI" \
           HARNESS_FETCH=0 HARNESS_REF="$Q_REF" bash "$SUP" "$sub" 2>&1)"
  Q_RC=$?
}

# (1) A MATCHED pair starts: with no OR, the queue is DERIVED from the checkout's own remote.
qsup start "$Q/tortoise-repo" "$Q/st-derived"
[ "$Q_RC" -eq 0 ] && ok "start PROCEEDS when OR is unset and the queue derives from the checkout's origin" \
                  || bad "start FALSE-BLOCKED a matched pair (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"controller started"*) ok "start: the matched pair reached the launch" ;;
  *) bad "start: never reached the launch for a matched pair — $Q_OUT" ;;
esac
# …and the DERIVED value is what the controller session receives, not the raw/absent $OR.
grep -qF "OR='daniel-ospina/tortoise'" "$Q/st-derived/cmd" 2>/dev/null \
  && ok "start: the session was handed the DERIVED queue (OR=daniel-ospina/tortoise)" \
  || bad "start: the session command does not carry the derived queue — $(cat "$Q/st-derived/cmd" 2>/dev/null)"

# (2) The OVERRIDE path: an explicit OR EQUAL to the remote is accepted.
qsup start "$Q/tortoise-repo" "$Q/st-explicit" OR=daniel-ospina/tortoise
[ "$Q_RC" -eq 0 ] && ok "start ACCEPTS an explicit OR that equals the checkout's remote (the override path)" \
                  || bad "start refused an explicit OR that MATCHES the remote — a false block: $Q_OUT"

# (2b) GitHub owner/repo names are CASE-INSENSITIVE: the same pair spelled in another case must be
# accepted here too, or `check` (which folds) answers "this machine can run it" and `start` then dies
# — the #1745 false-pass shape on the one fact the design calls single-sourced (#1856 review).
qsup start "$Q/tortoise-repo" "$Q/st-case" OR=Daniel-Ospina/Tortoise
[ "$Q_RC" -eq 0 ] && ok "start ACCEPTS an explicit OR that differs from the remote only in CASE (one repo, one queue)" \
                  || bad "start false-blocked a case-only spelling of the same repo — $Q_OUT"

# (3) A MISMATCH refuses, naming BOTH values, the remote it read, and the repo the machine needs.
qsup start "$Q/agent-repo" "$Q/st-mismatch" OR=daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] && ok "start REFUSES the measured pair (queue=tortoise standing in an agent-infra checkout)" \
                  || bad "start returned 0 for the measured mismatched pair — the cell would run and judge nothing"
case "$Q_OUT" in
  *"daniel-ospina/tortoise"*) ok "the refusal names the QUEUE repo" ;;
  *) bad "the refusal does not name the queue — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"daniel-ospina/agent-infra"*) ok "the refusal names the CHECKOUT's repo" ;;
  *) bad "the refusal does not name the checkout's repo — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"https://github.com/daniel-ospina/agent-infra.git"*) ok "the refusal names the REMOTE it read" ;;
  *) bad "the refusal does not name the remote — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"MUST BE a checkout"*) ok "the refusal says which repo the machine NEEDS (provisioning is unambiguous)" ;;
  *) bad "the refusal does not say what must exist — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"controller started"*) bad "start CLAIMED success on a mismatched pair" ;;
  *) ok "start never claims 'controller started' on a mismatched pair" ;;
esac
# The refusal must land BEFORE anything is written or launched: no seeded $O, no session.
{ [ ! -e "$Q/st-mismatch/o" ] && [ ! -e "$Q/st-mismatch/up" ]; } \
  && ok "the refusal happens BEFORE any write: nothing seeded, no session created" \
  || bad "a mismatched cell wrote state / created a session before refusing"

# (4) THE TORTOISE DEFAULT IS GONE. With no OR, an agent-infra checkout targets the AGENT-INFRA
# queue — the queue follows the checkout instead of a hard-coded default. (On the pre-fix script this
# arm reddens: the session is handed OR='daniel-ospina/tortoise'.)
qsup start "$Q/agent-repo" "$Q/st-follows"
[ "$Q_RC" -eq 0 ] && ok "with no OR, a matched pair still starts (no default to mismatch against)" \
                  || bad "start refused an agent-infra checkout with no OR — $Q_OUT"
grep -qF "OR='daniel-ospina/agent-infra'" "$Q/st-follows/cmd" 2>/dev/null \
  && ok "the queue FOLLOWS the checkout: an agent-infra tree gets the agent-infra queue, not tortoise" \
  || bad "the session was not handed the checkout's own repo — $(cat "$Q/st-follows/cmd" 2>/dev/null)"

# (5) A pair that cannot be READ is refused: cannot-verify is never a pass in this file.
qsup start "$Q/no-origin-repo" "$Q/st-noremote"
[ "$Q_RC" -ne 0 ] && ok "start REFUSES a checkout with no origin remote (the queue cannot be read)" \
                  || bad "start accepted a checkout whose queue cannot be read — $Q_OUT"
case "$Q_OUT" in
  *"cannot read the QUEUE"*) ok "the unreadable-pair refusal names what could not be read" ;;
  *) bad "the unreadable-pair refusal is not explained — $Q_OUT" ;;
esac
# An explicit OR does not rescue it: an override that cannot be verified against a remote is unproven.
qsup start "$Q/no-origin-repo" "$Q/st-noremote2" OR=daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] && ok "an explicit OR cannot substitute for a remote it cannot be verified against" \
                  || bad "start accepted an unverifiable explicit OR — $Q_OUT"

# (6) A malformed OR is refused (a typo must not become a queue target no `gh --repo` can resolve).
qsup start "$Q/tortoise-repo" "$Q/st-invalid" OR=tortoise
[ "$Q_RC" -ne 0 ] && ok "start REFUSES an OR that is not <owner>/<repo>" \
                  || bad "start accepted OR=tortoise — $Q_OUT"

# (7) The parser covers the shapes a clone actually records: scp-like origin derives the same queue.
git -C "$Q/tortoise-repo" remote set-url origin git@github.com:daniel-ospina/tortoise.git
qsup start "$Q/tortoise-repo" "$Q/st-scp"
[ "$Q_RC" -eq 0 ] && ok "a scp-style origin (git@host:owner/repo.git) derives the same queue" \
                  || bad "start rejected a scp-style origin — $Q_OUT"
git -C "$Q/tortoise-repo" remote set-url origin https://github.com/daniel-ospina/tortoise.git

# (7b) The SCHEME is an allow-list, and a scp-like URL's pre-colon part must be a HOST. Both were
# fail-OPEN holes a reviewer reproduced: `git clone file://localhost/<path>` RECORDS
# `file://localhost/<owner>/<repo>` as origin, which passed every other check here and derived a queue
# target from a LOCAL PATH; and a local path may carry both `@` and `:` (`/home/u@srv:o/r.git`), which
# the scp-like branch read as host/repo. Deriving a host/repo pair that nothing said was one is exactly
# the "invention, not a read" this gate exists to refuse. (Both arms redden on the pre-fix script:
# with no derivation there is no refusal at all, so `start` returns 0.)
git -C "$Q/tortoise-repo" remote set-url origin file://localhost/daniel-ospina/tortoise.git
qsup start "$Q/tortoise-repo" "$Q/st-file-scheme"
[ "$Q_RC" -ne 0 ] && ok "start REFUSES a file:// origin (a filesystem remote names no repo on a git host)" \
                  || bad "start derived a queue from a file:// remote — a local path read as a host/repo pair: $Q_OUT"
case "$Q_OUT" in
  *"cannot derive the QUEUE"*) ok "the file:// refusal names the underivable queue" ;;
  *) bad "the file:// refusal is not explained — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"https://, http://, ssh://"*) ok "the underivable refusal lists the accepted scheme forms (an operator can act on it)" ;;
  *) bad "the underivable refusal does not say which forms are accepted — $Q_OUT" ;;
esac
git -C "$Q/tortoise-repo" remote set-url origin /home/u@srv:daniel-ospina/tortoise.git
qsup start "$Q/tortoise-repo" "$Q/st-local-path"
[ "$Q_RC" -ne 0 ] && ok "start REFUSES a local path that carries both @ and : (it is not a host/repo pair)" \
                  || bad "start read a local path as host/repo (scp-like branch) — $Q_OUT"
# (7c) A LEADING EMPTY PATH SEGMENT is REFUSED, not repaired (cross-parser lockstep, review round 2, P2).
# `path="${path#/}"` used to DROP that empty segment, so `git@host:/<owner>/<repo>.git` (an ssh form git
# accepts) and a doubled slash after the host derived a queue HERE while repo-slug.sh REFUSED the same
# origin — and this parser's answer is the value the controller receives as an explicit `OR`, which
# orch-loop.sh uses AS GIVEN. Two entry points, one origin, two answers. Reddens on the pre-fix script:
# the segment was repaired, `start` returned 0, and no "cannot derive the QUEUE" was printed.
for _emptyseg in "git@github.com:/daniel-ospina/tortoise.git" \
                 "https://github.com//daniel-ospina/tortoise.git" \
                 "ssh://git@github.com:22//daniel-ospina/tortoise.git"; do
  git -C "$Q/tortoise-repo" remote set-url origin "$_emptyseg"
  qsup start "$Q/tortoise-repo" "$Q/st-empty-seg"
  [ "$Q_RC" -ne 0 ] && ok "start REFUSES an origin with a leading empty path segment ($_emptyseg)" \
                    || bad "start derived a queue from $_emptyseg — the empty segment was repaired, not refused: $Q_OUT"
done
# …and the refusal is the QUEUE derivation, not some unrelated precondition.
git -C "$Q/tortoise-repo" remote set-url origin "git@github.com:/daniel-ospina/tortoise.git"
qsup start "$Q/tortoise-repo" "$Q/st-empty-seg"
case "$Q_OUT" in
  *"cannot derive the QUEUE"*) ok "the leading-empty-segment refusal IS the queue derivation (not another precondition)" ;;
  *) bad "the leading-empty-segment case refused for an UNRELATED reason — $Q_OUT" ;;
esac
# …while the accepted shapes still derive: an ssh:// URL with an explicit port, and an http:// URL.
git -C "$Q/tortoise-repo" remote set-url origin ssh://git@github.com:22/daniel-ospina/tortoise.git
qsup start "$Q/tortoise-repo" "$Q/st-ssh-port"
[ "$Q_RC" -eq 0 ] && ok "an ssh:// origin with an explicit port derives the same queue" \
                  || bad "start rejected ssh://git@github.com:22/… — $Q_OUT"
git -C "$Q/tortoise-repo" remote set-url origin http://github.com/daniel-ospina/tortoise.git
qsup start "$Q/tortoise-repo" "$Q/st-http"
[ "$Q_RC" -eq 0 ] && ok "an http:// origin derives the same queue" \
                  || bad "start rejected an http:// origin — $Q_OUT"
git -C "$Q/tortoise-repo" remote set-url origin https://github.com/daniel-ospina/tortoise.git

# (7d) A TRAILING SLASH IS THE SAME REPO HERE TOO — and this copy of the accept list had drifted
# (review of #3188, P2). `refresh-candidates.sh` had already learned that `git remote add` accepts
# `https://github.com/<owner>/<repo>/` and that humans type it, so its three copies of the predicate
# carry the four trailing-slash spellings. THIS copy (in `resolve_repo`, the auto-derive path a cell
# with no exported `$REPO` takes) did not, so the two entry points disagreed on a URL-shaped origin:
# `refresh --check` derived the checkout and proceeded, `start`/`check` died "REPO is not set and no
# single checkout could be derived" — the #1745/#1856 two-authorities class, in the fail-closed
# direction. Every arm below is a POSITIVE derivation (not a pair of absences) and each spelling is
# its own fixture, so deleting one spelling from THIS copy reddens exactly its own row. The control at
# the end keeps them honest: a trailing-slash origin naming ANOTHER repo is still refused.
# ⛔ THE PER-ROW $O IS SEEDED AND THE ROW ASSERTS rc=0 (review of #3188, P2). The first version of this
# block left $O unseeded, so `check` died one gate PAST the resolver (cmd_check's worker-scripts
# precondition) in every fixture: the rows could only report "the resolver PRINTED its derivation
# line" while the verb this fix exists for still exited non-zero — the block's own framing ("check
# died") was never demonstrated, and a green row proved less than a reader would read into it. Seeding
# the shipped set ($SEED_WORKERS, derived from the supervisor at the top of this file) lets `check` run
# to its verdict, so each spelling now pins the END STATE — rc=0 AND the CELL CAN RUN banner — rather
# than a log line that a later regression could print while still refusing. Same lesson as (h4)'s "A
# POSITIVE ASSERTION, NOT TWO ABSENCES" in refresh-provision.test.sh.
T7D="$T/trailslash"; mkdir -p "$T7D"
T7D_N=0
for t7d_spelling in \
  "https://github.com/acme/trailslash/" \
  "https://github.com/acme/trailslash.git/" \
  "git@github.com:acme/trailslash/" \
  "git@github.com:acme/trailslash.git/"
do
  T7D_N=$((T7D_N + 1))
  t7d_repo="$T7D/repo-$T7D_N"
  ai_init_repo "$t7d_repo"
  git -C "$t7d_repo" remote set-url origin "$t7d_spelling"
  t7d_real="$(cd "$t7d_repo" && pwd -P)"
  mkdir -p "$T7D/o-$T7D_N"
  seed_site "$LINENO"; for f in $SEED_WORKERS; do : > "$T7D/o-$T7D_N/$f"; done
  T7D_OUT="$(env -u REPO Q_STATE="$T7D/st-$T7D_N" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" \
             ENV_FILE="$Q/keys.env" OR=acme/trailslash SESSION="ai3188-$T7D_N-$$" O="$T7D/o-$T7D_N" \
             WORKDIR="$t7d_repo" HARNESS="$Q/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
             HARNESS_REF="$Q_REF" \
             MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
             bash "$SUP" check 2>&1)"; T7D_RC=$?
  case "$T7D_OUT" in
    *"REPO was not set — using $t7d_real"*)
      ok "(7d) the auto-derive adopts a checkout whose origin is '$t7d_spelling' (trailing slash = same repo)" ;;
    *)
      bad "(7d) FALSE-BLOCKED a trailing-slash origin '$t7d_spelling' (rc=$T7D_RC) — the other verbs derive it: $T7D_OUT" ;;
  esac
  case "$T7D_OUT" in
    *"no single checkout could be derived"*)
      bad "(7d) '$t7d_spelling' reached the underivable refusal" ;;
    *)
      ok "(7d) …and '$t7d_spelling' never reaches the underivable refusal" ;;
  esac
  [ "$T7D_RC" -eq 0 ] \
    && ok "(7d) …so check PROCEEDS on '$t7d_spelling' (rc=0 — the verb the false block killed, not just the resolver)" \
    || bad "(7d) check still exited $T7D_RC for '$t7d_spelling' AFTER the resolver adopted it: the false block moved, it did not close — $T7D_OUT"
  case "$T7D_OUT" in
    *"CELL CAN RUN A CONTROLLER"*)
      ok "(7d) …and reaches its verdict (the CELL CAN RUN banner), so the derivation is not the end of the pass" ;;
    *)
      bad "(7d) '$t7d_spelling' was adopted but check never reached its verdict — an early exit past the resolver still reads as a pass otherwise: $T7D_OUT" ;;
  esac
done
# The CONTROL: the same trailing-slash SHAPE naming another repo is still not adopted, so the four rows
# above pin the accept list rather than "a trailing slash is always accepted". (Unique slugs on both
# sides keep this hermetic: no box has a checkout whose origin is acme/trailslash*.) Its $O is
# deliberately left UNSEEDED: this arm's whole claim is that the refusal IS the derivation — which the
# block's own third row pins by name — so seeding could only blur which gate answered.
mkdir -p "$T7D/other" "$T7D/st-other"; ai_init_repo "$T7D/other"
git -C "$T7D/other" remote set-url origin "https://github.com/acme/something-else/"
T7D_OUT="$(env -u REPO Q_STATE="$T7D/st-other" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" \
           ENV_FILE="$Q/keys.env" OR=acme/trailslash SESSION="ai3188-other-$$" O="$T7D/o-other" \
           WORKDIR="$T7D/other" HARNESS="$Q/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
           HARNESS_REF="$Q_REF" \
           MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
           bash "$SUP" check 2>&1)"; T7D_RC=$?
[ "$T7D_RC" -ne 0 ] && ok "(7d) the trailing-slash shape naming ANOTHER repo is still REFUSED" \
                   || bad "(7d) adopted a trailing-slash origin that names another repo — $T7D_OUT"
case "$T7D_OUT" in
  *"no single checkout could be derived"*) ok "(7d) …and the refusal is the derivation (not an unrelated precondition)" ;;
  *) bad "(7d) the control refused for an UNRELATED reason, so the four rows above prove nothing: $T7D_OUT" ;;
esac

# (8) `check` refuses the same pair `start` refuses — a preflight that says YES where `start` dies is
# a FALSE PASS on exactly the question its verdict answers.
qsup check "$Q/agent-repo" "$Q/st-check" OR=daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] && ok "check REFUSES the mismatch too (no green preflight for a cell that cannot start)" \
                  || bad "check certified the mismatched pair — $Q_OUT"
# ⛔ The reason must be the QUEUE gate, not some unrelated precondition: pre-fix `cmd_check` dies
# earlier ("worker scripts missing from $O" in the §12 fixture), so a bare rc assertion also passed on
# the PRE-FIX script and would stay green if `assert_queue_target` were deleted from cmd_check.
# Name the refusal, so the arm proves the gate and reddens on the pre-fix script.
case "$Q_OUT" in
  *"DIFFERENT repos"*) ok "check's refusal IS the queue gate (both verbs assert the same pair)" ;;
  *) bad "check refused for an UNRELATED reason, so the queue gate in cmd_check is unproven: $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"daniel-ospina/agent-infra"*) ok "check's refusal names the CHECKOUT's repo too" ;;
  *) bad "check's refusal does not name the checkout's repo — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) bad "check printed the CELL CAN RUN banner for a mismatched pair" ;;
  *) ok "check: no CELL CAN RUN banner on a mismatched pair" ;;
esac
# (8b) agent-infra#2093 indicator (c): the VERDICT `check` prints for this pair is named. "Lane-1 is
# merge-inert" was discovered by reading merge logs; a preflight whose whole job is to answer before
# the harm must use the word, so an operator greps ONE term across box, doc and issue.
case "$Q_OUT" in
  *"MERGE-INERT"*) ok "check's refusal names the state: MERGE-INERT (indicator c, agent-infra#2093)" ;;
  *) bad "check refused the mismatch without naming MERGE-INERT — $Q_OUT" ;;
esac
# …and it hands over the ONE-LINE fix as a command, not a description: Required #3 of #2093 is a repair
# path that does not require reading the supervisor's source.
case "$Q_OUT" in
  *"$Q_FIX_SED '$Q/keys.env'"*) ok "check's refusal carries a copy-pasteable one-line fix (the exact ENV_FILE, not a placeholder, and anchored to ALL the shapes keys.env carries)" ;;
  *) bad "check's refusal does not carry the one-line fix, or carries the '^OR=' form that no-ops on an 'export OR=' line — $Q_OUT" ;;
esac
# ⛔ THE REPAIR PATH IS THE PRODUCT HERE (Required #3 of #2093: an operator must be able to fix the box
# WITHOUT reading this source), so it is asserted BEHAVIOURALLY on the shape a real cell carries rather
# than as a printed string: the command is EXTRACTED FROM THE REFUSAL ITSELF and run on an export-shaped
# `keys.env`, so the row is tied to the supervisor's own bytes and not to a copy of them here. It reddens
# on a revert to `^OR=`: the extracted command then matches no line, `sed` exits 0 having edited nothing,
# and the operator returns to the identical refusal — the dead end the string says it exists to avoid.
# ⛔ Only the SUPERVISOR-DRIVEN rows are kept. An earlier version also ran a widened `sed` held in this
# file and asserted the line was gone; that row could not vary under any mutation of the diff (it tested a
# string literal in the test), which is the inert-assertion class this PR's own review flags. The
# extracted-command row below covers the same behaviour and DOES vary.
Q_EXP="$Q/keys-export.env"; printf 'export OR=daniel-ospina/tortoise\n' > "$Q_EXP"
# `qsup`/`qverb` pass ENV_FILE="$Q/keys.env" unconditionally, so this arm spells its invocation out: the
# subject IS a different ENV_FILE.
Q_OUT2=''; Q_RC2=0
Q_OUT2="$(env -u OR Q_STATE="$Q/st-export-shape" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" \
          ENV_FILE="$Q_EXP" SESSION="ai2093exp-$$" O="$Q/st-export-shape/o" REPO="$Q/agent-repo" \
          HARNESS="$Q/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$Q_REF" \
          bash "$SUP" check 2>&1)"; Q_RC2=$?
case "$Q_OUT2" in
  *"MERGE-INERT"*) ok "fixture: an 'export OR=' keys.env reproduces the refusal (the shape a real cell carries)" ;;
  *) bad "fixture: the 'export OR=' keys.env did not reach the refusal — $Q_OUT2" ;;
esac
Q_PRT=''; Q_PRT="$(printf '%s\n' "$Q_OUT2" | sed -n "s/.*sed -i -E '\([^']*\)'.*/\\1/p" | head -1)"
[ -n "$Q_PRT" ] \
  && ok "the refusal prints a runnable command for the operator to paste (extracted its sed pattern from the output)" \
  || bad "could not extract a runnable 'sed -i -E …' command from the refusal — the operator has nothing to paste: $Q_OUT2"
# ⛔ THE EXTRACTION IS RE-EXECUTED HERE, SO IT MUST NOT DEPEND ON GNU sed: `sed -i -E` on BSD/macOS takes
# `-E` as `-i`'s suffix, so ERE never turns on, the pattern runs as BRE (where `(|)`, `+`, `?`, `{}` are
# literal), matches nothing, and exits 0 having edited NOTHING — the very silent no-op this row exists to
# catch, manufactured by the test on the one host that runs it (`-E` + a temp file is flavour-agnostic).
[ -n "$Q_PRT" ] && { sed -E "$Q_PRT" "$Q_EXP" > "$Q_EXP.t" && mv "$Q_EXP.t" "$Q_EXP"; }
grep -q 'OR=' "$Q_EXP" \
  && bad "the command the refusal PRINTS leaves an 'export OR=' line intact — it exits 0 having edited nothing, so the operator returns to the identical refusal" \
  || ok "the command the refusal PRINTS really removes an 'export OR=' line (the repair path works on the shape a cell carries)"
# …and the repair is worth something: the SAME box, with the line now gone, is no longer refused on the pair.
Q_OUT3=''; Q_OUT3="$(env -u OR Q_STATE="$Q/st-export-shape3" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" \
          ENV_FILE="$Q_EXP" SESSION="ai2093exp3-$$" O="$Q/st-export-shape3/o" REPO="$Q/agent-repo" \
          HARNESS="$Q/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$Q_REF" \
          bash "$SUP" check 2>&1)"; Q_RC3=$?
# ⛔ ABSENCE OF THE REFUSAL IS NOT PROOF OF A REPAIR (review P3): any OTHER non-zero exit, or an
# unrelated `die`, also fails to print `MERGE-INERT`, so an absence-only assertion passes for the wrong
# reason. The positive claim is that `check` now reaches its ACCEPTING path and SAYS SO — the same
# `ok: queue … == checkout …` line the recipe's step 3 tells the operator to expect.
# ⛔ AND `rc` IS NOT THE SIGNAL HERE: this fixture is a bare state dir with no worker scripts in `o/`, so
# `check` always exits non-zero on 'worker scripts missing …' (pre-existing, unrelated to the pair, and
# present on the unmutated tree) — asserting rc=0 would test the fixture, not the repair. The state may
# also read `— explicit` rather than `— derived`: the load-time OR="$QUEUE_REPO" re-feeds the derived
# value, and both are ACCEPTING states. So assert exactly the fact this row exists for: the pair is
# ACCEPTED, on one of the two accepting states, and the refusal is gone.
case "$Q_OUT3" in
  *"MERGE-INERT"*|*"DIFFERENT repos"*) bad "after the repair the box is STILL MERGE-INERT — the one-line fix did not repair the pair: $Q_OUT3" ;;
  *"ok: queue daniel-ospina/agent-infra == checkout "*" — derived"*|*"ok: queue daniel-ospina/agent-infra == checkout "*" — explicit"*)
    ok "…and after the repair \`check\` ACCEPTS the pair on its accepting path ('ok: queue … == checkout … — derived|explicit'), not merely silent about the refusal" ;;
  *) bad "the refusal is gone, but \`check\` never reached its ACCEPTING path — it failed for an UNRELATED reason (rc=$Q_RC3), so the repair is unproven: $Q_OUT3" ;;
esac

# (9) `status` answers "is this cell pointed at what it is standing in?" on ONE line, and REPORTS a
# mismatch rather than refusing: it is the verb an operator runs to discover the pair is wrong.
qsup status "$Q/tortoise-repo" "$Q/st-status-ok"
[ "$Q_RC" -eq 0 ] && ok "status: a matched pair reports (rc=0)" \
                  || bad "status returned $Q_RC for a matched pair — $Q_OUT"
[ "$(printf '%s\n' "$Q_OUT" | grep -cF "queue: daniel-ospina/tortoise @ $Q/tortoise-repo")" = 1 ] \
  && ok "status: prints the pair on ONE line (the repo the queue targets, next to the checkout path)" \
  || bad "status does not print the queue/checkout pair on one line — $Q_OUT"
case "$Q_OUT" in
  *"[ok — derived from the checkout]"*) ok "status: names the pair as derived from the checkout" ;;
  *) bad "status does not say the pair is matched — $Q_OUT" ;;
esac
qsup status "$Q/agent-repo" "$Q/st-status-bad" OR=daniel-ospina/tortoise
[ "$Q_RC" -eq 0 ] && ok "status: a MISMATCH is reported, not refused (it must stay answerable)" \
                  || bad "status exited $Q_RC on a mismatch — the operator loses the diagnostic"
# ⛔ …AND THE VERDICT MUST DESCRIBE THE CODE, NOT ONE OF ITS FOUR LEGS (review P3): a box that is DOWN
# but still carries `.desired` refuses `stop` with no controller live, so "while a controller is live"
# told an operator the opposite of what `stop` does. Pin the wider condition so the overstatement
# cannot drift back.
case "$Q_OUT" in
  *"MISMATCH"*"anything a stop would end"*) ok "status: the mismatch line names the condition stop actually applies (not 'while a controller is live')" ;;
  *) bad "(9b) status's mismatch line does not name the condition 'stop' applies, so an operator on a down-but-.desired box is told 'stop' will work and is then refused: $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"queue: daniel-ospina/tortoise @ $Q/agent-repo"*"MISMATCH"*) ok "status: the mismatch line carries both values and the verdict" ;;
  *) bad "status's mismatch line does not name both sides — $Q_OUT" ;;
esac
# ⛔ NO CHECKOUT IS ITS OWN STATE, NOT AN "UNREADABLE ORIGIN" (#1977 review, P2). With `REPO` unset
# there is no checkout and therefore no origin remote to be unreadable, and rendering it as one sends
# the operator hunting an origin problem on a repo that does not exist — while the path printed empty
# (`@ — origin <none>`). `status` is the very verb that must DISCOVER this, so it names the cause and
# the missing value. rc stays 0: the verb reports, it does not refuse.
qsup status "" "$Q/st-status-nocheckout"
[ "$Q_RC" -eq 0 ] && ok "status: an UNSET REPO still answers (rc=0) — it is the verb an operator discovers it with" \
                  || bad "status exited $Q_RC with no checkout, so nothing answers the discovery question"
case "$Q_OUT" in
  *"@ <unset>"*) ok "status: names the missing checkout value (<unset>) instead of printing an empty path" ;;
  *) bad "status printed no <unset> placeholder for a missing REPO — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"NO CHECKOUT"*) ok "status: says NO CHECKOUT when REPO is unset" ;;
  *) bad "status did not name the missing checkout as the cause — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"no origin remote"*) bad "status blamed a missing origin remote on a checkout that does not exist — $Q_OUT" ;;
  *) ok "status: does not misattribute the missing checkout to an unreadable origin" ;;
esac
# ── (l) THE SESSION'S ENV IS CARRIED INSIDE THE COMMAND STRING — AND GH_REPO IS NOT ──────────────
# MEASURED 2026-10-21, two failures with one root: a tmux session is served the TMUX SERVER's
# environment, not the caller's, so an ambient export silently vanishes when a server already exists —
# the loop on one cell died `FATAL REPO is not set`. And a cell's pushed `keys.env` carried
# `export GH_REPO=daniel-ospina/tortoise`, which gh honours as the DEFAULT repo for every command, so
# agent-infra rails on that box graded a tortoise PR and printed `ALREADY MERGED` over zero work.
# Both halves are asserted on the SHIPPED string, executed the way tmux executes it: the recorded
# command is run under `env -i` (no caller environment at all — the worst-case server) with ONLY the
# final controller exec replaced by a probe. Nothing else is rewritten, so an `export` moved back out
# of the string fails here even though the string still mentions the name.
say_case "the session env lives INSIDE the command string, and GH_REPO is neutralised (#2216 class)"
# ⛔ THIS ARM PROVES NEUTRALISATION, SO ITS keys.env MUST AGREE WITH THE CHECKOUT — THE SPLIT IS NOW
# DECIDED AND THIS IS THE HALF THAT MAY STILL PROCEED (#2235). A global export naming a DIFFERENT repo
# is a STOP-WORK REFUSAL in the supervisor (`assert_gh_repo_conformance`, §12 below), so leaving the
# old `GH_REPO=daniel-ospina/tortoise` line here made this arm and §12 assert opposite outcomes for the
# same input: §12 demanded a refusal, and this arm demanded rc 0. It reddened as 4 cascading failures
# on CI at b3830ff — the refusal fired, no session was created, and the three stmts below that read the
# recorded argv all reported 'could not recover' as knock-ons. The value here is $Q/agent-repo's OWN
# repo, which is the only shape that reaches the launch; what is still asserted (and is the point of the
# #2216/#2235 leak) is that an AGREEING export is not a licence to deliver the value into the session.
# ⛔ SNAPSHOT THE SHARED keys.env: this arm's whole point is an AGREEING global export, and arms below
# drive `stop` against a TORTOISE checkout through the SAME file. Leaving it in place made this arm a
# latent fixture leak: `stop`'s #2235 pre-flight then correctly refused six later arms ("GH_REPO names a
# DIFFERENT repository"), which is a behaviour of the new gate, not a defect in it (measured).
_KEYS_SNAPSHOT="$(cat "$Q/keys.env" 2>/dev/null)"; _KEYS_EXISTED=0; [ -f "$Q/keys.env" ] && _KEYS_EXISTED=1
printf 'export GH_REPO=daniel-ospina/agent-infra\n' > "$Q/keys.env"
qsup start "$Q/agent-repo" "$Q/st-env"
[ "$Q_RC" -eq 0 ] && ok "start proceeds with a keys.env that exports a GLOBAL GH_REPO naming THIS checkout (agreeing is neutralised, not refused)" \
                  || bad "start refused a cell merely because its keys.env carries an agreeing GH_REPO: $Q_OUT"
# ⛔ THE COMMAND UNDER TEST IS THE CONTROLLER'S, NOT THE DOCTOR'S. The stub records a single `cmd`
# file and the LAST session launched is the doctor (`bash cell-doctor.sh loop`), so reading that file
# graded the WRONG command string — this check then reported "unproven" rather than red, which is the
# false-negative shape it exists to avoid. The controller's own argv line is the one naming orch-loop.sh.
_CTRL_ARGV="$(grep -F 'orch-loop.sh' "$Q/st-env/argv" 2>/dev/null | tail -1)"
_COMMAND=""
if [ -n "$_CTRL_ARGV" ]; then
  _COMMAND="${_CTRL_ARGV#*-c }"   # drop `new-session -d -s <sess> -c `
  _COMMAND="${_COMMAND#* }"       # drop the -c DIRECTORY (the harness path; it carries no spaces)
fi
[ -n "$_COMMAND" ] || bad "could not recover the controller's command string from the stub argv — the env-in-session assertions would grade nothing"
# (1) STATIC: the unset is inside the string, AFTER the keys.env source (otherwise the source puts it
# back — the file is re-sourced by the session itself) and BEFORE the controller exec.
_ranks="$(printf '%s\n' "$_COMMAND" | awk '{ i=index($0,"keys.env"); j=index($0,"unset GH_REPO"); k=index($0,"orch-loop.sh");
    print (i>0 && j>i && k>0 && j<k) ? "ordered" : "out-of-order" }')"
case "$_ranks" in
  ordered) ok "the unset GH_REPO is inside the command string, after the keys.env source and before the controller exec" ;;
  *) bad "the unset GH_REPO is missing or misplaced in the command string — a session that re-sources keys.env would carry the global repo: $_COMMAND" ;;
esac
# (2) RUNTIME: run the SHIPPED string the way tmux does (env -i + the server's environment) with only
# the controller exec swapped for a probe. This is what proves the values SURVIVE into the session.
# The prefix is taken by PARAMETER EXPANSION (strip from the single `bash '<harness>/orch-loop.sh'`
# tail), not by a regex: the string is full of shell metacharacters and a pattern that half-matched
# would silently build a probe that proves nothing.
_PROBE="$Q/st-env/probe.sh"
# ⛔ NO QUOTED GLOB IN THE STRIP: in `${var%pattern}` a quoted `'*'` is a LITERAL asterisk, so
# `${_COMMAND%bash '*'}` matches nothing and the probe silently fell back to the whole string (measured
# here — the failed match is why the honest branch below is "could not build" rather than a false pass).
_PROBE_CMD="$(printf '%s' "$_COMMAND" | sed "s#bash '[^']*/orch-loop[.]sh'.*##")"
if [ -n "$_PROBE_CMD" ] && [ "$_PROBE_CMD" != "$_COMMAND" ]; then
  printf '%s\n' "$_PROBE_CMD" > "$_PROBE"
  printf 'printf "REPO=%%s GH_REPO=%%s OR=%%s\\n" "$REPO" "${GH_REPO:-<unset>}" "$OR" > "%s"\n' \
    "$Q/st-env/inside" >> "$_PROBE"
  ( cd / && env -i PATH=/usr/bin:/bin HOME="$Q/home" bash "$_PROBE" >/dev/null 2>&1 )
  _INSIDE="$(cat "$Q/st-env/inside" 2>/dev/null)"
  case "$_INSIDE" in
    *"REPO=$Q/agent-repo"*) ok "the launcher's REPO SURVIVES into the session under env -i (\"$_INSIDE\")" ;;
    *) bad "REPO did not survive into the session (got '$_INSIDE') — the loop would die FATAL REPO is not set" ;;
  esac
  case "$_INSIDE" in
    *"GH_REPO=<unset>"*) ok "GH_REPO is EMPTY inside the session even though keys.env exported it globally" ;;
    *GH_REPO=?*) bad "the session inherited a GLOBAL GH_REPO ('$_INSIDE') — every gh call on this box would default to that repo" ;;
    *) bad "the probe did not report GH_REPO at all ('$_INSIDE') — cannot-verify is not a pass here" ;;
  esac
else
  bad "could not build the runtime probe from the recorded command string — the env-in-session claim is unproven (tail: '${_COMMAND: -160}')"
fi
# RESTORE the shared keys.env — everything below must not inherit this arm's agreeing export.
if [ "$_KEYS_EXISTED" = 1 ]; then printf '%s\n' "$_KEYS_SNAPSHOT" > "$Q/keys.env"; else rm -f "$Q/keys.env"; fi
# (3) The bring-up half: it must not WRITE a global GH_REPO, and it must drop one that is pushed.
grep -nE '^[[:space:]]*(export[[:space:]]+)?GH_REPO=' "$BRINGUP" >/dev/null 2>&1 \
  && bad "cloud-cell-bringup.sh WRITES/EXPORTS a global GH_REPO — the repo must be per-invocation state" \
  || ok "cloud-cell-bringup.sh writes no global GH_REPO"
grep -qF 'unset GH_REPO' "$BRINGUP" \
  && ok "cloud-cell-bringup.sh DROPS a GH_REPO pushed through keys.env (the measured wrong-repo defect)" \
  || bad "cloud-cell-bringup.sh does not neutralise a pushed GH_REPO"
# ── §12b) THE DEPLOY SEQUENCE IS PRE-FLIGHTED, NOT JUST ITS LAST STEP (agent-infra#2093) ────────
# MEASURED, lane-1 (`docs/ops/fleet-harness-baseline.md` §3.2): `keys.env` carried
# `OR=daniel-ospina/agent-infra` with `REPO=/tmp/cell-t3`, whose origin is tortoise — so every
# agent-infra merge looked for the agent-infra rail inside a tortoise checkout and refused (#1764).
# The pair gate (#1901) was CORRECT and already in `check`/`start`; the defect was ORDERING. The
# documented deploy is `stop` → `start` (because `apply` refuses while a controller runs), so on this
# box the only step that SUCCEEDED was the irreversible one: the controller was killed and then
# `start` refused, leaving the box stopped with its harness unrefreshed — strictly worse than the
# 8-day-old sha it was found on. That is why it was left running instead of repaired.
#
# These arms drive the SHIPPED `stop` against a seeded "started cell" and assert the fix's whole
# point: the operator learns "not deployable" WITHOUT having lost the running controller. The
# non-vacuity check is the suite's documented method — run with
# `SUP=<origin/main copy> bash scripts/cloud-cell-supervisor.test.sh` and watch THESE arms, and only
# these, go red (pre-fix `stop` kills the session and drops the marker on a mismatched pair).
say_case "the deploy sequence is pre-flight-gated, not only its last step (agent-infra#2093)"

# A state dir shaped like a STARTED cell: the desired-state marker (`stop`'s first removal), a stop
# generation (`stop`'s second write), and a session the tmux double reports as up. ⛔ No `orch-loop.sh`
# process exists for it, so `stop`'s OWNERSHIP checks are what a `--force` arm reaches after the gate —
# which is exactly the proof `--force` got PAST the gate.
# ⛔ THE PANE PROOF IS LOAD-BEARING, NOT DECORATION (review P2 at the end of #2093). `cmd_stop`'s kill
# path refuses to signal a machine-scoped session name it cannot prove it owns (#1856, the kill-path
# `die` "session … nothing in it can be proven to be this state dir's controller" — ⛔ cited by its
# TEXT, not a line number: a number here went stale the moment this PR grew the file, which is the
# failure mode the comment it describes was written about), and
# the proof it reads is the session's own pane command naming `$O`. Without `$1/pane` that proof FAILS
# on the PRE-FIX supervisor too — it dies at the ownership check before `tmux kill-session` is ever
# reached, so `$S1/up` survived the mutant AND the fix, and "NOTHING LOST: the controller session was
# not killed" could not vary (measured: it printed ✅ on `origin/main`'s supervisor). Seeding the pane is
# what makes main's `stop` actually reach `tmux kill-session`, which removes `$S/up` in the double, so
# the row now reddens on exactly the code the change removes.
seed_started_cell() { # <state dir>
  mkdir -p "$1/o/state/roles" || return 1
  : > "$1/o/state/roles/.desired" || return 1
  printf '3\n' > "$1/o/state/roles/.stop-generation" || return 1
  : > "$1/up" || return 1
  printf "bash -lc O='%s' orch-loop.sh\n" "$1/o" > "$1/pane" || return 1
}
sgen() { cat "$1/o/state/roles/.stop-generation" 2>/dev/null; }

# qverb — run any verb against a state dir that is NOT wiped, so a SEQUENCE can be observed. `qsup`
# wipes by design (each of §12's arms is independent); the arms below are about what survives a step.
qverb() { # <verb> <repo> <state dir> <or|''> [supervisor args…]
  local sub="$1" repo="$2" st="$3" orv="$4"; shift 4
  Q_OUT="$(env -u OR ${orv:+OR="$orv"} Q_STATE="$st" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" \
           ENV_FILE="$Q/keys.env" SESSION="ai2093-$$" O="$st/o" REPO="$repo" HARNESS="$Q/harness" \
           HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$Q_REF" bash "$SUP" "$sub" "$@" 2>&1)"
  Q_RC=$?
}

branch_repair_rows() { # <arm label> <case pattern for THIS branch's own clause>
  case "$Q_OUT" in
    $2) ok "(R$1) the refusal names ITS OWN repair, not the shared default tail" ;;
    *) bad "(R$1) the refusal does not carry this branch's repair clause — the operator is pointed at a repair this branch never showed: $Q_OUT" ;;
  esac
  case "$Q_OUT" in
    *"with the ONE-LINE FIX above"*) bad "(R$1) the refusal points at 'the ONE-LINE FIX above', which this branch NEVER PRINTS — the operator's next step is a line that does not exist" ;;
    *) ok "(R$1) …and it does NOT point at a ONE-LINE FIX this branch never printed" ;;
  esac
}

# (1) `stop` on a LIVE mismatched cell REFUSES, and loses nothing. This is indicator (a)'s first half.
S1="$Q/st2093-stop"; rm -rf "$S1"; mkdir -p "$S1"; seed_started_cell "$S1" \
  || bad "fixture: could not seed a started-cell state dir"
qverb stop "$Q/agent-repo" "$S1" daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] && ok "stop: REFUSES the mismatched pair instead of stopping the box (#2093)" \
                  || bad "stop returned 0 on a mismatched pair — it stopped a box it cannot restart: $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*) ok "stop's refusal IS the queue gate (not an unrelated precondition)" ;;
  *) bad "stop refused/failed for an UNRELATED reason, so the pre-flight is unproven: $Q_OUT" ;;
esac
# Required #2: name BOTH sides, the checkout's ACTUAL origin, and the one-line fix.
case "$Q_OUT" in
  *"daniel-ospina/tortoise"*) ok "stop's refusal names the QUEUE target (OR)" ;;
  *) bad "stop's refusal does not name the queue target — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"$Q/agent-repo"*"daniel-ospina/agent-infra"*) ok "stop's refusal names the CHECKOUT and its actual repo" ;;
  *) bad "stop's refusal does not name the checkout and its repo — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"https://github.com/daniel-ospina/agent-infra.git"*) ok "stop's refusal names the ORIGIN URL it read" ;;
  *) bad "stop's refusal does not name the origin it read — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"MERGE-INERT"*) ok "stop's refusal names the state: MERGE-INERT" ;;
  *) bad "stop's refusal does not name MERGE-INERT — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"$Q_FIX_SED '$Q/keys.env'"*) ok "stop's refusal carries the one-line fix, with this cell's real ENV_FILE" ;;
  *) bad "stop's refusal does not carry a copy-pasteable fix — $Q_OUT" ;;
esac
# …and it says, in the message, that the refusal is a pre-flight and how to override it. A stop that
# declines to stop and does not say so is its own trap.
case "$Q_OUT" in
  *"NOTHING WAS STOPPED"*) ok "stop says NOTHING WAS STOPPED (the operator is not left guessing)" ;;
  *) bad "stop does not say that nothing was stopped — $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"stop --force"*) ok "stop names the escape hatch (--force) for an operator who means to stop anyway" ;;
  *) bad "stop's refusal names no way past it — $Q_OUT" ;;
esac
# ⛔ NOTHING IRREVERSIBLE HAPPENED: this is the assertion the whole change exists for. The marker
# `stop` drops first is intact, the stop generation is unchanged (an in-flight start's fence is
# untouched), the controller session was never killed, and no stop/doctor verb claimed success.
[ -f "$S1/o/state/roles/.desired" ] \
  && ok "NOTHING LOST: the desired-state marker is still there (the cell is still started)" \
  || bad "stop REMOVED .desired on a refused stop — the cell is now half-stopped"
[ "$(sgen "$S1")" = 3 ] \
  && ok "NOTHING LOST: the stop generation was not bumped (no in-flight start was superseded)" \
  || bad "stop bumped the stop generation on a refused stop (got '$(sgen "$S1")')"
[ -f "$S1/up" ] \
  && ok "NOTHING LOST: the controller session was not killed" \
  || bad "stop killed the controller session on a refused stop"
# ⛔ "NOTHING WAS STOPPED" MUST ALSO COVER THE SESSION CLAIM (review P2, second half). The refusal
# says nothing was stopped, so ANY line asserting the controller session was cleared is the same false
# claim — and on the pre-fix supervisor it is exactly what the refused stop prints before dying at
# `start`, having already killed the session (measured on `origin/main`: "cleared this state dir's
# leftover session …"). Left out of the bad set, this row could not vary; with it, the row reddens on
# the code the change removes instead of confirming it.
case "$Q_OUT" in
  *"controller stopped"*|*"doctor loop stopped"*|*"not running"*|*"cleared this state dir's leftover session"*) bad "stop reported a stopped/cleared cell although it refused: $Q_OUT" ;;
  *) ok "stop never claims the cell was stopped (or its session cleared)" ;;
esac

# (2) INDICATOR (a): the DOCUMENTED deploy (`stop` -> `start`) on this box leaves it exactly as found —
# running its old harness — and never "stopped and unrefreshed". `start` runs in the SAME state dir.
qverb start "$Q/agent-repo" "$S1" daniel-ospina/tortoise
[ -f "$S1/o/state/roles/.desired" ] && [ "$(sgen "$S1")" = 3 ] && [ -f "$S1/up" ] \
  && ok "stop→start on a mismatch leaves the box RUNNING its old harness (indicator a)" \
  || bad "after stop→start the box is not as it was found (marker=$([ -f "$S1/o/state/roles/.desired" ] && echo present || echo GONE) gen=$(sgen "$S1") session=$([ -f "$S1/up" ] && echo up || echo GONE))"
# ⛔ NO `start`-SIDE ASSERTION ROWS ABOVE, DELIBERATELY — AND NOT AS COVERAGE (agent-infra#3442 rule 3:
# "Either make it reachable or delete it. A comment explaining why it cannot fail is not a fix").
# `qverb start` above is FIXTURE for the box-as-found row, which is indicator (a)'s assertion — and
# that row reddens when the gate is deleted. The three rows that used to grade `start`'s own refusal
# (rc≠0, "start's refusal IS the queue gate", and "never claims 'controller started'"), plus the
# earlier "the refused start seeded nothing into $O" row, were all DELETED as INERT per that rule: they
# could not discriminate this change. ⛔ THE GROUND IS DISCRIMINATION, NOT REACHABILITY — `start` DOES run
# code this diff touches (`assert_queue_target`, which now carries a stop tail), so what this diff
# changes for `start` is the WORDS of its refusal (the MERGE-INERT label, the one-line fix), never its
# verdict. A row pinning the verdict therefore cannot redden on any mutation of this diff, and a row
# pinning the OLD words would redden on the fix ITSELF — neither separates a mutant from the fix.
# `start` calls `assert_queue_target` with NO argument, so `local verb=""` appends nothing; it still
# refuses at its own #1901 gate before `harness_apply`; and even with `stop`'s gate deleted it dies in
# the leftover-session branch, never at the launch. MEASURED, not reasoned: the suite run against
# `origin/main`'s supervisor prints these rows ✅ while the box-as-found row goes ❌. Pinning `start`'s own ordering is a real property, but it
# needs its own `start`-side arm whose mutant reaches `harness_apply` — a different diff.

# (3) NON-VACUITY, the other direction: `stop` must NOT refuse a cell it has nothing to lose on, and
# must not refuse a MATCHED pair. Two arms, because both are ways the new gate could false-block:
#  (3a) matched pair, started cell -> stop proceeds (the gate stays silent).
S3="$Q/st2093-ok"; rm -rf "$S3"; mkdir -p "$S3"; seed_started_cell "$S3"
rm -f "$S3/up" "$S3/pane"   # a cell that is started-but-down: stop has a target (the marker) and no session to kill
qverb stop "$Q/tortoise-repo" "$S3" ''
[ "$Q_RC" -eq 0 ] && ok "stop: a MATCHED pair still stops normally (rc=0 — no false block)" \
                  || bad "stop FALSE-BLOCKED a matched pair (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*|*"MERGE-INERT"*) bad "the queue gate fired on a matched pair: $Q_OUT" ;;
  *) ok "stop: the queue gate is silent on a matched pair" ;;
esac
[ ! -e "$S3/o/state/roles/.desired" ] \
  && ok "stop: the matched cell is really stopped (the marker is gone)" \
  || bad "stop did not carry out the stop on a matched pair"
[ "$(sgen "$S3")" = 4 ] \
  && ok "stop: the stop generation was bumped (an in-flight start is fenced, as before)" \
  || bad "stop did not bump the generation on a matched pair (got '$(sgen "$S3")')"
#  (3b) mismatched pair but NOTHING RUNNING -> stop answers. This fixture is an EMPTY state dir (no
#  `.desired`, no session, no doctor loop, no controller pid, and no process carrying `O=<this state
#  dir>` from anywhere) — a cell with NONE of those five legs loses nothing, and `stop` is the verb an
#  operator reaches for on a box that is wrong (the same doctrine `status` and orchestrator-bringup.sh's
#  stop already carry). The sixth condition, a process table that cannot be read, is also absent here
#  (the read succeeds on this host), so this fixture is exactly "nothing to end". ⛔ A cell that is
#  already DOWN but still carries `.desired` is NOT this fixture: the marker is the first leg, so that
#  one refuses and needs
#  `--force` (see the comment above `stop_would_end_something`).
S4="$Q/st2093-idle"; rm -rf "$S4"; mkdir -p "$S4/o"
qverb stop "$Q/agent-repo" "$S4" daniel-ospina/tortoise
[ "$Q_RC" -eq 0 ] && ok "stop: an IDLE mismatched box still answers (nothing to lose; no false block)" \
                  || bad "stop refused an idle box on a broken pair (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*) bad "the pre-flight fired with nothing to stop: $Q_OUT" ;;
  *) ok "stop: the pre-flight is narrow — this idle box has nothing a stop would end, so it is not refused" ;;
esac

#  (3c) A PEER SESSION IS NOT EVIDENCE OF OURS (review P2, #1856's recorded decision). `SESSION` is
#  MACHINE-SCOPED (`orch` by default) — one name for every state dir on the box — so "a session with
#  this name exists" says nothing about who owns it. `stop`'s KILL path already proves ownership by the
#  session's own pane command before signalling anything; the PRE-FLIGHT must apply the same proof, or
#  a cell that is down for ITSELF is refused because a neighbour's `orch` is up, and the refusal points
#  at a session this state dir does not own. Semantically this is the same test, not a weaker one: a
#  session we cannot prove we own is one `stop` will REFUSE to kill, so it is not something a stop would
#  end. Without the `list-panes` case in the double this arm cannot even be expressed — which is exactly
#  why the double gained one.
S4B="$Q/st2093-peer"; rm -rf "$S4B"; mkdir -p "$S4B/o"
: > "$S4B/up"                                                     # a session with THIS name is up…
printf "bash -lc O='%s' orch-loop.sh\n" "$Q/peer-repo/o" > "$S4B/pane"   # …and its pane names a PEER dir
qverb stop "$Q/agent-repo" "$S4B" daniel-ospina/tortoise
# The discriminating row: the QUEUE PRE-FLIGHT must not have fired. (rc may still be non-zero — see the
# next row — because the KILL path applies the same #1856 proof and refuses to signal a session it cannot
# prove. That is the point: one proof, so the pre-flight and the kill give the same answer about who owns
# a machine-scoped name.)
case "$Q_OUT" in
  *"DIFFERENT repos"*|*"MERGE-INERT"*) bad "the queue pre-flight fired because a PEER session shares the machine-scoped name — it counted a session this state dir does not own (rc=$Q_RC): $Q_OUT" ;;
  *) ok "stop: a PEER cell's session under the same machine-scoped name does NOT trip the queue pre-flight (#1856 ownership proof)" ;;
esac
# ⛔ ONE REFUSAL, TWO INDEPENDENT FACTS — BOTH ASSERTED, BOTH LIVE (review P3). The message arm below
# used to test `cannot be proven`, a substring this refusal NEVER contains (the kill path says "nothing in
# it can be proven to be this state dir's controller"), so it could not fire and the run silently fell
# through to the marker arm. Each is now its own row: the MESSAGE (the kill path told the operator it would
# not signal a session it cannot prove) and the EFFECT (the peer's `up` marker is still there). Deleting the
# kill path's proof reddens BOTH.
case "$Q_OUT" in
  *"proven to be this state dir"*|*"does NOT belong to this state dir"*)
    ok "…and when stop does proceed, the KILL path applies the SAME ownership proof (pre-flight and kill agree about ownership, one rule)" ;;
  *) bad "(3c) the kill path did not report an ownership failure — it either signalled a session it cannot prove, or refused for an UNRELATED reason (rc=$Q_RC): $Q_OUT" ;;
esac
[ -f "$S4B/up" ] \
  && ok "…and the KILL path left the PEER session ALONE (rc=$Q_RC, its 'up' marker survives) — a machine-scoped name it cannot prove was never signalled" \
  || bad "stop KILLED a session it cannot prove it owns (the peer's 'up' marker is gone) — the #1856 ownership proof is missing from the kill path (rc=$Q_RC): $Q_OUT"
#  (3d) THE POSITIVE CONTROL for (3c): the same live-session shape whose pane DOES name this state dir
#  must still refuse — otherwise (3c) could be satisfied by deleting the session leg entirely, which
#  would quietly drop the one signal that catches a controller whose pid reads are blind.
S4C="$Q/st2093-owned"; rm -rf "$S4C"; mkdir -p "$S4C/o"
: > "$S4C/up"
printf "bash -lc O='%s' orch-loop.sh\n" "$S4C/o" > "$S4C/pane"
qverb stop "$Q/agent-repo" "$S4C" daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] && ok "stop: a session whose OWN pane command names this state dir still counts as live (3c is not a deleted leg)" \
                  || bad "stop ignored a live session that provably belongs to this state dir — the pre-flight lost its session leg (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*) ok "…and it refuses through the queue gate, before anything is signalled" ;;
  *) bad "(3d) refused for an unrelated reason, so the ownership control proves nothing: $Q_OUT" ;;
esac
[ -f "$S4C/up" ] \
  && ok "(3d) NOTHING LOST: the provably-ours session survived the refused stop (the double now honours kill-session)" \
  || bad "(3d) the session was killed on a refused stop"

#  (3f) A LEAKED FOREIGN-ROOT CONTROLLER IS SOMETHING A STOP WOULD END (review P2). It is invisible to
#  EVERY ownership read — its script path is outside this $O and outside $HARNESS, and no lock names it —
#  yet `reap_own_foreign_root_leaks "$O"`, the statement right after the gate, TERM/KILLs it. Without
#  its own leg, `stop` skipped the gate on a pair it cannot use and then killed that live controller,
#  leaving the box stopped with `start` refusing: the lane-1 outcome this pre-flight exists to prevent.
#  The fixture is exactly a leak by that definition: a real `.../orch-loop.sh` process carrying
#  `O=<this state dir>`, from a foreign root, with no lock naming it.
if [ -d "$(printf '/proc')" ]; then
  S4F="$Q/st2093-leak"; rm -rf "$S4F"; mkdir -p "$S4F/o/state/roles" "$Q/foreign-root/scripts"
  printf '#!/bin/sh\nsleep 300\n' > "$Q/foreign-root/scripts/orch-loop.sh"
  chmod +x "$Q/foreign-root/scripts/orch-loop.sh"
  # NOTE: $O is passed by `env`, which is what `_controller_env_state_dir` reads out of /proc/<pid>/environ.
  env O="$S4F/o" bash "$Q/foreign-root/scripts/orch-loop.sh" >/dev/null 2>&1 &
  Q_LEAK_PID=$!
  sleep 0.3
  qverb stop "$Q/agent-repo" "$S4F" daniel-ospina/tortoise
  [ "$Q_RC" -ne 0 ] \
    && ok "(3f) stop REFUSES while a controller leaked from a foreign harness root is live (the reap would signal it)" \
    || bad "(3f) stop skipped the gate with a leaked foreign-root controller present — the reap that follows kills it and strands the box (rc=$Q_RC): $Q_OUT"
  case "$Q_OUT" in
    *"DIFFERENT repos"*) ok "(3f) …and it refuses through the QUEUE gate, before the reap can signal anything" ;;
    *) bad "(3f) refused for an unrelated reason, so the leak leg proves nothing: $Q_OUT" ;;
  esac
  kill -9 "$Q_LEAK_PID" 2>/dev/null; wait "$Q_LEAK_PID" 2>/dev/null
  #  The paired control: the SAME shape with the marker present is refused by the marker leg, so (3f)'s
  #  refusals cannot be satisfied by a fixture that is simply always refused.
  S4G="$Q/st2093-leak-marked"; rm -rf "$S4G"; mkdir -p "$S4G/o/state/roles"; : > "$S4G/o/state/roles/.desired"
  qverb stop "$Q/tortoise-repo" "$S4G" ''
  [ "$Q_RC" -eq 0 ] \
    && ok "(3f) …and a MATCHED pair with only the marker still stops normally (the leak leg adds no false block)" \
    || bad "(3f) the leak leg false-blocked a matched pair (rc=$Q_RC): $Q_OUT"
else
  # Not a PASS and not a FAIL: the leg is inert here BY DESIGN (the reap signals nothing without /proc),
  # and counting it as green would be the inert-row defect this suite keeps removing.
  echo "  ⊘ (3f) SKIPPED — no /proc on this host, so the leak reap never signals and the leg is inert by design"
fi

#  ⛔ THE OTHER FOUR LEGS NEED THEIR OWN FIXTURES (review P3). Until (3g)-(3i) existed, every mismatched
#  fixture in this suite ALSO satisfied the provably-own-session leg (`seed_started_cell` seeds `.desired`
#  and a session whose pane names $1/o), and the only marker-only fixtures were MATCHED pairs asserting
#  that the gate stays SILENT. So deleting the marker leg — the one the doc calls the strictest, and the
#  only leg that can see a box that is already DOWN — left this suite green. Each arm below seeds ONE
#  leg on a mismatched pair and asserts the refusal comes from the QUEUE gate, followed by a control
#  that removes that one thing and asserts the SAME state dir then stops: so the arm reddens if the leg
#  is deleted, AND reddens if the fixture is refused for an unrelated reason.

#  (3g) THE MARKER ALONE. A DOWN box that still carries `.desired` is the state the doc singles out: no
#  session, no loop, no controller, and yet a `stop` would clear the marker that makes `start` safe.
S4H="$Q/st2093-marker"; rm -rf "$S4H"; mkdir -p "$S4H/o/state/roles"; : > "$S4H/o/state/roles/.desired"
qverb stop "$Q/agent-repo" "$S4H" daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] \
  && ok "(3g) stop REFUSES on the MARKER alone — a down box that still carries \`.desired\` is something a stop would end" \
  || bad "(3g) stop skipped the gate on a \`.desired\`-only state dir — the marker leg is unpinned (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*) ok "(3g) …and it refuses through the QUEUE gate (not an unrelated precondition)" ;;
  *) bad "(3g) refused for an unrelated reason, so the marker leg proves nothing: $Q_OUT" ;;
esac
#  The paired control: the SAME state dir with the marker removed has nothing to end, so it stops. If
#  this row reddens, the fixture was refused by something other than the marker and (3g) is vacuous.
rm -f "$S4H/o/state/roles/.desired"
qverb stop "$Q/agent-repo" "$S4H" daniel-ospina/tortoise
[ "$Q_RC" -eq 0 ] \
  && ok "(3g) …and with the marker removed the SAME state dir stops (so the marker is what refused, and the gate does not false-block an empty dir)" \
  || bad "(3g) the empty-dir control was refused too (rc=$Q_RC), so (3g) cannot show the marker is what refused: $Q_OUT"

#  (3h) THE DOCTOR LOOP ALONE — the in-flight pass a `stop` would interrupt mid-write.
S4I="$Q/st2093-loop"; rm -rf "$S4I"; mkdir -p "$S4I/o/state/roles"
bash -c 'trap "" TERM; while :; do sleep 1; done' & Q_LOOP_PID=$!
sleep 0.3
q_ident="$(sed 's/.*) //' "/proc/$Q_LOOP_PID/stat" 2>/dev/null | awk '{print $20}')"
case "$q_ident" in ''|*[!0-9]*) q_ident="$(ps -p "$Q_LOOP_PID" -o lstart= 2>/dev/null)" ;; *) q_ident="proc:$q_ident" ;; esac
printf '%s\n' "$Q_LOOP_PID" > "$S4I/o/state/roles/loop.pid"
printf '%s|%s\n' "$Q_LOOP_PID" "$q_ident" > "$S4I/o/state/roles/loop.ident"
qverb stop "$Q/agent-repo" "$S4I" daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] \
  && ok "(3h) stop REFUSES while the doctor loop is live (no marker, no session: the loop leg alone)" \
  || bad "(3h) stop skipped the gate with a live doctor loop recorded — the loop leg is unpinned (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*) ok "(3h) …and it refuses through the QUEUE gate" ;;
  *) bad "(3h) refused for an unrelated reason, so the loop leg proves nothing: $Q_OUT" ;;
esac
#  Control: end the recorded loop and the same state dir stops (it is the loop, not the record's shape).
kill -KILL "$Q_LOOP_PID" 2>/dev/null; wait "$Q_LOOP_PID" 2>/dev/null
qverb stop "$Q/agent-repo" "$S4I" daniel-ospina/tortoise
[ "$Q_RC" -eq 0 ] \
  && ok "(3h) …and with the loop ended the SAME state dir stops (a dead loop.pid is not something to end)" \
  || bad "(3h) a state dir whose loop is dead was refused (rc=$Q_RC), so (3h) cannot show the loop is what refused: $Q_OUT"

#  (3i) THE OWNED CONTROLLER PID ALONE — a controller running from $O/orch-loop.sh, which is neither a
#  provable session nor the doctor loop nor a marker. This is the leg that makes `stop` safe on a cell
#  whose tmux session was lost: the controller is live, so tearing down is an irreversible act.
S4J="$Q/st2093-pid"; rm -rf "$S4J"; mkdir -p "$S4J/o/state/roles"
printf '#!/bin/sh\nsleep 300\n' > "$S4J/o/orch-loop.sh"; chmod +x "$S4J/o/orch-loop.sh"
bash "$S4J/o/orch-loop.sh" >/dev/null 2>&1 & Q_OWN_PID=$!
sleep 0.3
qverb stop "$Q/agent-repo" "$S4J" daniel-ospina/tortoise
[ "$Q_RC" -ne 0 ] \
  && ok "(3i) stop REFUSES while a controller runs from this state dir (no marker, no session: the controller-pid leg alone)" \
  || bad "(3i) stop skipped the gate with an owned controller live — the pid leg is unpinned (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"DIFFERENT repos"*) ok "(3i) …and it refuses through the QUEUE gate" ;;
  *) bad "(3i) refused for an unrelated reason, so the pid leg proves nothing: $Q_OUT" ;;
esac
kill -KILL "$Q_OWN_PID" 2>/dev/null; wait "$Q_OWN_PID" 2>/dev/null
qverb stop "$Q/agent-repo" "$S4J" daniel-ospina/tortoise
[ "$Q_RC" -eq 0 ] \
  && ok "(3i) …and once that controller is gone the SAME state dir stops (the ownership read is what refused)" \
  || bad "(3i) a state dir with no live controller was refused (rc=$Q_RC), so (3i) cannot show the pid is what refused: $Q_OUT"

#  (3j) A GLOBAL `GH_REPO` IS THE SECOND WRONG-PAIR CONFIG `start` REFUSES (#2235), and until the
#  pre-flight ran that gate too, `stop` walked past it: a matched queue on a box whose GH_REPO named
#  another repo was STOPPED, and `start` then refused `GH_REPO names a DIFFERENT repository` — the lane-1
#  shape one refusal later. Pinned on the positive facts: the refusal names GH_REPO, it says NOTHING WAS
#  STOPPED (the verb-aware tail), and the marker survives; the control removes GH_REPO and the same state
#  dir then stops. ⛔ ITS OWN ENV FILE, DELIBERATELY: the shared `$Q/keys.env` is written by earlier arms,
#  so a control that merely stopped exporting GH_REPO could still inherit one from the file — measured as a
#  "control" that refused for the very reason it was meant to exclude. The file is also NEVER CREATED,
#  which makes this fixture the AMBIENT shape the refusal's own caveat covers (an `export GH_REPO` in the
#  shell, not a line in keys.env): if the tail only said "remove the line from $ENV_FILE", the operator here
#  would be sent to edit a file that does not exist, which is the dead end the OR clauses already avoid.
S4K="$Q/st2093-ghrepo"; rm -rf "$S4K"; mkdir -p "$S4K/o/state/roles"; : > "$S4K/o/state/roles/.desired"
ghstop() { env -u OR Q_STATE="$S4K" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" ENV_FILE="$Q/keys-3j.env" \
             SESSION="ai2093gh-$$" O="$S4K/o" REPO="$Q/tortoise-repo" HARNESS="$Q/harness" HARNESS_REPO="$AI" \
             HARNESS_FETCH=0 HARNESS_REF="$Q_REF" "$@" bash "$SUP" stop 2>&1; }
Q_OUT="$(ghstop env GH_REPO=daniel-ospina/agent-infra)"; Q_RC=$?
[ "$Q_RC" -ne 0 ] \
  && ok "(3j) stop REFUSES when a global GH_REPO names another repo (the #2235 gate is in the pre-flight)" \
  || bad "(3j) stop proceeded with GH_REPO naming another repo, so 'start' will refuse what 'stop' just did (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"GH_REPO names a DIFFERENT repository"*) ok "(3j) …and the refusal is the GH_REPO gate, not the queue gate" ;;
  *) bad "(3j) refused for an unrelated reason, so the #2235 pre-flight proves nothing: $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"NOTHING WAS STOPPED"*) ok "(3j) …and the refusal says NOTHING WAS STOPPED and names the --force escape (the stop tail reaches this gate too)" ;;
  *) bad "(3j) the GH_REPO refusal carries no stop tail, so an operator who meant to stop cannot tell nothing was stopped or how to force it: $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"drop an ambient"*) ok "(3j) …and the tail names the ambient case too (this fixture's export is in the environment, and its keys file does not exist)" ;;
  *) bad "(3j) the tail says only 'remove the line from \`\$ENV_FILE\`', which for an ambient export sends the operator to a file that does not carry it: $Q_OUT" ;;
esac
[ -f "$S4K/o/state/roles/.desired" ] \
  && ok "(3j) …and the marker is still there (the refusal was ahead of the first irreversible act)" \
  || bad "(3j) the marker was removed despite the refusal — the gate ran too late"
Q_OUT="$(ghstop)"; Q_RC=$?
[ "$Q_RC" -eq 0 ] \
  && ok "(3j) …and with GH_REPO unset the SAME state dir stops (so GH_REPO is what refused)" \
  || bad "(3j) the control was refused too (rc=$Q_RC), so (3j) cannot show GH_REPO is what refused: $Q_OUT"

# (4) The escape hatch is REAL: `stop --force` on a live mismatched box gets past the gate and stops
# it. Without this arm, "refuses" could be satisfied by a wall no flag can pass.
S5="$Q/st2093-force"; rm -rf "$S5"; mkdir -p "$S5"; seed_started_cell "$S5"
qverb stop "$Q/agent-repo" "$S5" daniel-ospina/tortoise --force
case "$Q_OUT" in
  *"DIFFERENT repos"*) bad "--force did not get past the queue gate: $Q_OUT" ;;
  *) ok "stop --force gets PAST the queue gate (the refusal is not a wall)" ;;
esac
[ ! -e "$S5/o/state/roles/.desired" ] \
  && ok "stop --force really stops the box (the marker is dropped)" \
  || bad "stop --force still refused to act"
[ "$(sgen "$S5")" = 4 ] \
  && ok "stop --force bumps the generation (an in-flight start is still fenced)" \
  || bad "stop --force did not bump the generation (got '$(sgen "$S5")')"

# (5) A malformed command line is refused, not silently treated as a plain `stop`: a typo'd flag must
# not become "stop the box" on the one verb whose default is destructive.
S6="$Q/st2093-badflag"; rm -rf "$S6"; mkdir -p "$S6"; seed_started_cell "$S6"
qverb stop "$Q/tortoise-repo" "$S6" '' --forse
[ "$Q_RC" -ne 0 ] && ok "stop: an unknown flag is refused (not read as a plain stop)" \
                  || bad "stop accepted --forse and acted anyway"
[ -f "$S6/o/state/roles/.desired" ] \
  && ok "stop: a refused usage did not stop the cell" \
  || bad "a refused usage still dropped the marker"

# (6) THE ONE UNUSABLE STATE THAT REACHED `die` WITHOUT THE VERB'S TAIL (review P3). `assert_queue_target`
# begins `[ -n "$REPO" ] || assert_repo`, and `assert_repo` dies on ITS OWN line — so a cell with no
# derivable checkout was refused by `stop` with no "NOTHING WAS STOPPED" and no `--force`, on the verb an
# operator reaches for exactly when a box is wrong (a missing/moved keys.env is a plausible reason). Every
# other unusable state already carried the suffix. The fixture makes the derivation AMBIGUOUS (two
# candidate checkouts that both carry `origin`), because that is the deterministic way to reach the die
# without depending on whether /tmp/cell exists on the host — and `stop` must still refuse as a pre-flight.
# Reddens on the pre-fix supervisor (no pre-flight at all: `stop` proceeds, so the strings are absent).
S7="$Q/st2093-norepo"; rm -rf "$S7"; mkdir -p "$S7"; seed_started_cell "$S7"
rm -rf "$Q/home2"; mkdir -p "$Q/home2"; ai_init_repo "$Q/home2/cell"
git -C "$Q/home2/cell" remote set-url origin https://github.com/daniel-ospina/tortoise.git
Q_OUT=''; Q_RC=0
Q_OUT="$(env -u REPO -u OR Q_STATE="$S7" PATH="$Q/bin:$PATH" CELL_HOME="$Q/home2" \
         ENV_FILE="$Q/keys.env" SESSION="ai2093nr-$$" O="$S7/o" WORKDIR="$Q/tortoise-repo" \
         HARNESS="$Q/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$Q_REF" \
         bash "$SUP" stop 2>&1)"; Q_RC=$?
[ "$Q_RC" -ne 0 ] && ok "stop: refuses when no checkout can be derived (the box is not stopped blind)" \
                 || bad "stop proceeded with no derivable checkout (rc=$Q_RC): $Q_OUT"
case "$Q_OUT" in
  *"could be derived"*) ok "…and the refusal IS the missing-checkout path (not an unrelated precondition)" ;;
  *) bad "(6) refused for an unrelated reason, so the suffix check below proves nothing: $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"NOTHING WAS STOPPED"*) ok "…and it says NOTHING WAS STOPPED — the missing-checkout leg carries the stop tail too (review P3)" ;;
  *) bad "stop's missing-checkout refusal does NOT say that nothing was stopped — an operator cannot tell a pre-flight from a stop that failed halfway: $Q_OUT" ;;
esac
case "$Q_OUT" in
  *"stop --force"*) ok "…and it names the escape hatch (--force), as every other unusable state does" ;;
  *) bad "stop's missing-checkout refusal names no way past it — the one path that still strands the operator: $Q_OUT" ;;
esac
[ -f "$S7/o/state/roles/.desired" ] && [ "$(sgen "$S7")" = 3 ] \
  && ok "…and nothing was lost (marker intact, generation un-bumped)" \
  || bad "the missing-checkout refusal stopped the box (marker=$( [ -f "$S7/o/state/roles/.desired" ] && echo present || echo GONE) gen=$(sgen "$S7"))"
# …and the ONE-LINE FIX it must NOT name: this `die` (`assert_repo`'s own, the `safe_argv` refusal) fires BEFORE any
# `$onefix` exists, so the shared default tail sent the operator hunting for a line that had never been
# printed. Both rows use THIS arm's `$Q_OUT`, which is why they live here and not in block (7).
branch_repair_rows e '*Set REPO to a checkout of the repo this cell should work*'

# (7) EVERY BRANCH THAT PRINTS NO ONE-LINE FIX CARRIES ITS OWN REPAIR CLAUSE (review F1/P2, #3442
# rule 1). `queue_refusal_suffix` takes the branch's OWN repair sentence as `$2`, and its DEFAULT —
# "Repair the pair with the ONE-LINE FIX above" — is valid ONLY for the branch that prints that fix
# (`mismatch`, the one branch that passes no `$2`). The other five branches (`invalid`, `unreadable`,
# `underivable`, and the two `assert_repo` dies) print no such line, so the default there told the
# operator to apply a fix that had never been shown — the P3 defect the clause exists to remove.
# ⛔ WHY THESE ROWS EXIST AT ALL: before them NOTHING in this suite graded `$2`. Passing ONE argument
# at all six call sites (i.e. restoring the default everywhere) left the suite PASS=750 FAIL=0, because
# every earlier refusal row reads either the SHARED tail (`NOTHING WAS STOPPED`, `stop --force`) or the
# `mismatch` branch — which passes no `$2`, so its output is byte-identical either way. Absence is
# invisible to every other kind of review.
# ⛔ AND THE ABSENCE ROW IS THE ONE THAT ENCODES THE FIX: asserting the own clause is PRESENT could be
# satisfied by a message that carries it AND still ends by pointing at a fix it never printed.
# `sup:`'s sixth site (`*`, unknown state) is defensively unreachable — `QUEUE_STATE` is always set by
# `resolve_queue_target` — so it is not pinned here rather than pinned vacuously.
# (the helper itself is defined above arm (1), because arm (6) grades a `$2` site too)

# (Ra) `invalid` — OR is not `<owner>/<repo>`. Its clause reuses the SAME `$onefix_cmd` inline (one
# command, one place) instead of naming a fix above.
S8="$Q/st2093-invalid"; rm -rf "$S8"; mkdir -p "$S8"; seed_started_cell "$S8" \
  || bad "fixture (Ra): could not seed a started-cell state dir"
qverb stop "$Q/tortoise-repo" "$S8" tortoise
[ "$Q_RC" -ne 0 ] && ok "(Ra) stop: refuses a malformed OR (the branch is reached, so the rows below grade it)" \
                  || bad "(Ra) stop proceeded on a malformed OR — the branch is unreached and the rows below prove nothing: $Q_OUT"
branch_repair_rows a "*Fix OR to name an <owner>/<repo>*"

# (Rb) `unreadable` — the checkout has no origin remote. This is the branch where the generic advice is
# actively WRONG: there is no OR line to delete (none was read), so the clause must say so.
S9="$Q/st2093-unreadable"; rm -rf "$S9"; mkdir -p "$S9"; seed_started_cell "$S9" \
  || bad "fixture (Rb): could not seed a started-cell state dir"
qverb stop "$Q/no-origin-repo" "$S9" ''
[ "$Q_RC" -ne 0 ] && ok "(Rb) stop: refuses a checkout whose origin cannot be read (the branch is reached)" \
                  || bad "(Rb) stop proceeded on an unreadable queue — the branch is unreached: $Q_OUT"
branch_repair_rows b '*readable '\''origin'\'' remote*'

# (Rc) `underivable` — the origin exists but is not a URL form this parser accepts. Its clause names
# the `remote set-url` repair, and says deleting OR does NOT help (the queue is derived first).
S10="$Q/st2093-underivable"; rm -rf "$S10"; mkdir -p "$S10"; seed_started_cell "$S10" \
  || bad "fixture (Rc): could not seed a started-cell state dir"
rm -rf "$Q/underivable-repo"; ai_init_repo "$Q/underivable-repo" \
  || bad "fixture (Rc): cannot git init the underivable fixture"
git -C "$Q/underivable-repo" remote set-url origin file://localhost/daniel-ospina/tortoise.git \
  || bad "fixture (Rc): cannot set the underivable origin"
qverb stop "$Q/underivable-repo" "$S10" ''
[ "$Q_RC" -ne 0 ] && ok "(Rc) stop: refuses an underivable origin (the branch is reached)" \
                  || bad "(Rc) stop proceeded on an underivable origin — the branch is unreached: $Q_OUT"
branch_repair_rows c '*at a URL in one of those forms*'

# (Rd) the SECOND `assert_repo` die — a DERIVED checkout whose path carries a shell metacharacter.
# `cmd_stop` validates no `$REPO` of its own, so the derivation is the path that reaches it: `REPO` is
# unset, exactly one candidate matches the declared OR, and its path has a space (a quote, backtick or
# `$` would do as well — `safe_argv` refuses all of them). The clause must name a REPAIRABLE action;
# the shared default would send the operator to a ONE-LINE FIX about `OR` for a broken `REPO`.
S11="$Q/st2093-badpath"; rm -rf "$S11"; mkdir -p "$S11"; seed_started_cell "$S11" \
  || bad "fixture (Rd): could not seed a started-cell state dir"
rm -rf "$Q/badhome"; mkdir -p "$Q/badhome"
Q_BADREPO="$Q/bad repo"; rm -rf "$Q_BADREPO"; ai_init_repo "$Q_BADREPO" \
  || bad "fixture (Rd): cannot git init the metacharacter fixture"
git -C "$Q_BADREPO" remote set-url origin https://github.com/daniel-ospina/badpath-2093.git \
  || bad "fixture (Rd): cannot set the fixture origin"
Q_OUT=''; Q_RC=0
Q_OUT="$(env -u REPO Q_STATE="$S11" PATH="$Q/bin:$PATH" CELL_HOME="$Q/badhome" \
         ENV_FILE="$Q/keys.env" SESSION="ai2093bp-$$" O="$S11/o" WORKDIR="$Q_BADREPO" \
         OR=daniel-ospina/badpath-2093 HARNESS="$Q/harness" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
         HARNESS_REF="$Q_REF" bash "$SUP" stop 2>&1)"; Q_RC=$?
[ "$Q_RC" -ne 0 ] && ok "(Rd) stop: refuses a derived checkout whose path carries a metacharacter (the branch is reached)" \
                  || bad "(Rd) stop proceeded with a metacharacter in \$REPO — the branch is unreached: $Q_OUT"
branch_repair_rows d '*Set REPO to a checkout path with no quote or shell metacharacter*'

# (7e) moved: the FIRST `assert_repo` die (no derivable checkout) is driven by arm (6) above, and its
# own-clause/absence rows sit there — after arm (Rd) `$Q_OUT` carries (Rd)'s output, not (6)'s.

# ── (l) one owner per controller (agent-infra#1761) ───────────────────────────────────────────────
# The cell's controller answer must come from the harness's own AUTHORITY (the pid $O/.orch.lock
# names) and this cell's own orch-loop.sh processes — never from `tmux has-session` alone. Measured
# the failure this pins: a controller running outside the `orch` session (a leftover harness copy —
# #1761 contradiction 4) read STOPPED while it was merging, and `start` would launch a second one.
# ⛔ And the read must EXCLUDE descendants: orch-loop.sh spawns short-lived CHILDREN whose command
# line also matches (measured `93150 53696 … orch-loop.sh`), so a naive count reports a duplicate
# that is not there.
say_case "one owner per controller: the read is authoritative, scope-named, and descendant-aware (#1761)"
L="$T/own"; mkdir -p "$L/home" "$L/o" "$L/bin"
# A REAL checkout: main's queue gate (agent-infra#1901) reads `git -C $REPO remote get-url origin`
# BEFORE any ownership branch, so a fixture repo with no origin makes `start` die on the QUEUE gate
# and the ownership refusal is never exercised — the case would pass for the wrong reason on any
# future reordering. Give the fixture the origin the gate reads, and keep OR equal to it, so the
# ONLY refusal `start` can reach here is the one this case is about.
git init -q "$L/repo" 2>/dev/null || bad "fixture: cannot git init $L/repo"
git -C "$L/repo" remote add origin https://github.com/daniel-ospina/agent-infra.git 2>/dev/null \
  || bad "fixture: cannot set the fixture checkout's origin"
# The stub answers TERM (a bash waiting on a foreground child defers the trap to the child's exit),
# and spawns ONE short-lived CHILD whose command line also matches — the measured false-positive
# shape. The child's life is bounded because a real child exits on the lock; an eternal child would
# model a process the harness never has.
cat > "$L/o/orch-loop.sh" <<'STUB'
#!/bin/bash
trap 'exit 0' TERM INT
if [ "${STUB_CHILD:-0}" = 1 ]; then sleep 2; exit 0; fi
STUB_CHILD=1 bash "$0" &
while :; do sleep 1; done
STUB
chmod +x "$L/o/orch-loop.sh"
# A tmux double: no session unless the marker exists, and `new-session` RECORDS that it was called,
# so "start refused before creating a session" is asserted rather than assumed.
cat > "$L/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in
  has-session)
    t=""; while [ \$# -gt 0 ]; do case "\$1" in -t) t="\$2"; shift 2 ;; *) shift ;; esac; done
    t="\${t#=}"
    # NAME-AWARE. #1989's start heals a missing doctor loop on the "already running" path, and a
    # name-blind tmuxup marker then makes has-session -t SESSION true forever after - status reporting a
    # controller that stop already killed, which is the false pass this fixture exists to exclude.
    # (No backticks and no bare \$NAMES in this comment: the heredoc is UNQUOTED so it can expand \$L, and
    # bash EXECUTES backticked words and expands \$VARS in it - measured as \"start: command not found\"
    # and "SESSION: unbound variable" on every run. Same class as #672.)
    [ -f "$L/up.\$t" ] && exit 0; exit 1 ;;
  kill-session)
    t=""; while [ \$# -gt 0 ]; do case "\$1" in -t) t="\$2"; shift 2 ;; *) shift ;; esac; done
    t="\${t#=}"; rm -f "$L/up.\$t"; exit 0 ;;
  new-session)
    # Record the NAME: #1989's start heals a missing doctor loop on the "already running" path, and
    # that session is not a second CONTROLLER. A name-blind marker cannot tell them apart.
    # (No backticks here: this heredoc is UNQUOTED, so backticked words are EXECUTED - measured as
    # "start: command not found" / "tmuxup: command not found" on every run. Same class as #672.)
    n=""; while [ \$# -gt 0 ]; do case "\$1" in -s) n="\$2"; shift 2 ;; *) shift ;; esac; done
    printf '%s\n' "\$n" >> "$L/tmuxnames"
    [ -n "\$n" ] && : > "$L/up.\$n"
    : > "$L/tmuxup"; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$L/bin/tmux"
# #1989: `start` heals a missing doctor on the already-running path, so this fixture needs one — and a
# doctor SESSION the stub can create and kill by name.
write_doctor_stub "$L/o"
own_sup() { # <sub>
  PATH="$L/bin:$PATH" CELL_HOME="$L/home" ENV_FILE="$L/keys.env" SESSION="ai1761-$$" \
    O="$L/o" REPO="$L/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" \
    bash "$SUP" "$1" 2>&1
}
AI1761_PIDS=""
rm -f "$L/tmuxup" "$L/o/.orch.lock"
bash "$L/o/orch-loop.sh" & ROOT=$!
AI1761_PIDS="$ROOT"
printf '%s\n' "$ROOT" > "$L/o/.orch.lock"
sleep 0.6
CHILD="$(pgrep -P "$ROOT" 2>/dev/null | head -1)"
[ -n "$CHILD" ] && { AI1761_PIDS="$AI1761_PIDS $CHILD"; ok "fixture: the controller stub spawned a matching CHILD (pid $CHILD)"; } \
                 || bad "fixture: the controller stub spawned no child — the exclusion cannot be exercised"
# ⛔ COUNT NOW, NOT AFTER THE NEXT TWO SUPERVISOR CALLS. The child is deliberately short-lived
# (`sleep 2`), and the count used to be taken after two whole invocations — measured at 2086-2382ms
# against a child that dies at 2000ms, so the arm reddened on BYTE-IDENTICAL code (1-of-3, then
# 3-of-5 across runs), which reads as a regression in the ownership exclusion (#1856 review).
# Portable count: macOS `pgrep` has no `-c`, so `pgrep -cf` reads 0 on a Mac.
NAIVE="$(pgrep -f "$L/o/orch-loop.sh" 2>/dev/null | wc -l | tr -d ' ')"
[ "${NAIVE:-0}" -ge 2 ] && ok "fixture: a naive pgrep count sees $NAIVE (the exclusion is non-vacuous)" \
                      || bad "fixture: the naive count is ${NAIVE:-0} — the exclusion proves nothing"
# The read names the OWNER and its SCOPE — the #1761 verification read, not a session probe.
OUT="$(own_sup status)"
case "$OUT" in
  *"controller: RUNNING"*"pid $ROOT"*) ok "status: names the controller OWNER (pid $ROOT) from the lock" ;;
  *) bad "status: did not name the lock owner (pid $ROOT) — $OUT" ;;
esac
case "$OUT" in
  *"scope=own"*"repo=daniel-ospina/agent-infra"*) ok "status: names the scope and repo the controller owns" ;;
  *) bad "status: does not name scope/repo — $OUT" ;;
esac
[ -n "$CHILD" ] && { case "$OUT" in
  *"pid $ROOT $CHILD"*|*"pid $CHILD"*) bad "status: reported the controller's CHILD as a second controller" ;;
  *) ok "status: EXCLUDED the controller's child (a descendant is not a duplicate)" ;;
esac; }
# THE #1761 MECHANISM: a launcher removes the lock while the controller lives. The read must NOT
# fall back to STOPPED, and `start` must not launch a second controller.
rm -f "$L/o/.orch.lock"
OUT="$(own_sup status)"
case "$OUT" in
  *"controller: RUNNING"*"pid $ROOT"*) ok "status: still RUNNING after the lock was REMOVED (a launcher cannot hide the owner)" ;;
  *) bad "status: reported STOPPED while a controller ran without a lock — $OUT" ;;
esac
OUT="$(own_sup start)"
# The refusal must NAME the owner: "already running" alone cannot tell an operator which process to
# look at, and a pid-less line is what sends a reader hunting in the wrong place.
case "$OUT" in
  *"already running"*"pid $ROOT"*) ok "start: REFUSED while a controller owns this state dir, naming pid $ROOT" ;;
  *"already running"*) bad "start: refused WITHOUT naming the live pid ($ROOT) — $OUT" ;;
  *) bad "start: did NOT refuse a live controller: $OUT" ;;
esac
# ⛔ The CONTROLLER session must not be created; a healed DOCTOR session is #1989's intent and is
# asserted separately (it is not a second controller draining the queue).
if grep -qxF -- "ai1761-$$" "$L/tmuxnames" 2>/dev/null; then
  bad "start: created a CONTROLLER session despite a live controller"
else
  ok "start: no second CONTROLLER session was created"
fi
# Either this call created it, or an earlier arm in this fixture already had — both mean the cell is
# no longer without a doctor, which is what #1989 asks for.
{ [ -f "$L/up.$DOCTOR_SESSION" ] || grep -qxF -- "$DOCTOR_SESSION" "$L/tmuxnames" 2>/dev/null; } \
  && ok "start: the missing DOCTOR loop was healed on the already-running path (#1989)" \
  || bad "start: a live controller with no doctor was left without one (#1989) — names=[$(tr '\n' ' ' < "$L/tmuxnames" 2>/dev/null)] out=$(printf '%s' "$OUT" | tail -2 | tr '\n' ' ')"
# The child (a worker-shape transient) must be gone before `stop` asserts the state dir is clear.
for i in $(seq 1 40); do [ -n "$CHILD" ] && kill -0 "$CHILD" 2>/dev/null || break; sleep 0.25; done
# ⛔ RE-CREATE THE LOCK. The arm above removed it to prove `status` cannot be blinded by a deleted
# lock; without restoring it, `stop`'s "released lock" arm asserted a release of a file that was not
# there (`rm -f` succeeds on an absent path) — an assertion that cannot fail (#1856 review).
printf '%s\n' "$ROOT" > "$L/o/.orch.lock"
OUT="$(own_sup stop)"
case "$OUT" in
  *"not running"*) bad "stop: reported 'not running' over a live controller (no false STOPPED)" ;;
  *"released lock"*) ok "stop: signalled the live controller and released the lock" ;;
  *) bad "stop: did not complete: $OUT" ;;
esac
sleep 0.5
kill -0 "$ROOT" 2>/dev/null && bad "stop: the controller SURVIVED stop (a lock left for a live owner is #1761's duplicate)" \
                            || ok "stop: the controller is gone"
[ -e "$L/o/.orch.lock" ] && bad "stop: left the lock behind" || ok "stop: the lock was released only after the owner died"
OUT="$(own_sup status)"
case "$OUT" in
  *"controller: STOPPED"*) ok "status: STOPPED once the owner is genuinely gone" ;;
  *) bad "status: still reports a controller after stop — $OUT" ;;
esac

# ── #2402 cycle-2: a unit stop's EFFECT is read AFTER the teardown ─────────────────────────────────
# The effect check used to run AT the `systemctl stop` call, where the two states are indistinguishable:
#   (a) unit installed but DISABLED (the migration state) — the unit stop is a deliberate NO-OP and the
#       pid teardown stops the controller. Reading early failed a stop that then succeeded, and
#       `harness-down` turned that into a refusal over a quiet box;
#   (b) the OTHER scope's unit under `Restart=always` — the stop lands on the wrong manager and a
#       controller comes back AFTER the teardown. Only a post-teardown observation can see it, and
#       skipping the check whenever the addressed unit is disabled hides exactly this case.
say_case "stop on a service-managed box: the unit's effect is read AFTER the teardown"
S2="$T/svc2"; rm -rf "$S2"; mkdir -p "$S2/units" "$S2/o" "$S2/home" "$S2/repo" "$S2/bin"
# ⛔ THE FIXTURE CHECKOUT NEEDS ITS ORIGIN (#2093). `stop` now runs the queue-target pre-flight, so it
# reads `git -C $REPO remote get-url origin` the way `start`/`check` always have — and a fixture `repo`
# with no origin is the ONE shape a real cell never has. Without it every teardown arm below reddened
# on the #1901 gate instead of on the behaviour it pins (a false red that would hide a real regression
# in the unit stop). A real cell's checkout has an origin, so the fixture now has the one `OR` names.
cell_repo() { # <dir> <owner/repo> — a checkout that answers `remote get-url origin` like a real cell's
  git -C "$1" init -q 2>/dev/null || return 1
  git -C "$1" remote remove origin >/dev/null 2>&1 || true
  git -C "$1" remote add origin "https://github.com/$2.git" || return 1
}
cell_repo "$S2/repo" daniel-ospina/agent-infra || bad "fixture: could not give the svc2 checkout an origin"
: > "$S2/units/eldato-orchestrator.service"
cat > "$S2/bin/systemctl" <<'SH'
#!/bin/bash
[ "${1:-}" = "--user" ] && shift
case "${1:-}" in
  is-enabled) printf 'disabled\n'; exit 1 ;;
  is-active)  printf 'inactive\n'; exit 1 ;;
  stop)       [ -n "${SVC_HOOK:-}" ] && [ -x "${SVC_HOOK:-}" ] && "$SVC_HOOK"; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$S2/bin/systemctl"; cp "$L/o/orch-loop.sh" "$S2/o/orch-loop.sh"
svc_sup() { # <verb>
  PATH="$S2/bin:$PATH" SYSTEMCTL="$S2/bin/systemctl" SVC_HOOK="${SVC_HOOK:-}" \
    CONTROLLER_SYSTEM_UNIT_DIR="$S2/units" CONTROLLER_USER_UNIT_DIR="$T/no-user-units" \
    CELL_HOME="$S2/home" ENV_FILE="$S2/keys.env" SESSION="svc2402-$$" O="$S2/o" REPO="$S2/repo" \
    OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" CONTROLLER_STOP_TIMEOUT=3 \
    bash "$SUP" "$1" 2>&1
}
# (a) BENIGN migration state: the teardown stops it, and the verdict must be a clean stop.
rm -f "$S2/o/.orch.lock"; bash "$S2/o/orch-loop.sh" & S2P=$!
printf '%s\n' "$S2P" > "$S2/o/.orch.lock"; sleep 0.3
unset SVC_HOOK
S2_OUT="$(svc_sup stop)"; S2_RC=$?
[ "$S2_RC" -eq 0 ] && ok "stop: installed-but-DISABLED → rc=0 (the teardown's stop is not a false failure)" \
                   || bad "stop: rc=$S2_RC over a stop that succeeded — $S2_OUT"
case "$S2_OUT" in
  *'not reporting a stop'*) bad "stop: warned 'not reporting a stop' over a quiet box — $S2_OUT" ;;
  *) ok "stop: no false 'not reporting a stop' in the migration state" ;;
esac
kill -0 "$S2P" 2>/dev/null && kill -9 "$S2P" 2>/dev/null
# (b) a controller comes BACK after the teardown (the other scope's Restart=always): the verb must FAIL.
cat > "$S2/hook" <<SH
#!/bin/bash
( sleep 1; bash "$S2/o/orch-loop.sh" >/dev/null 2>&1 & printf '%s\n' "\$!" > "$S2/o/.orch.lock" ) >/dev/null 2>&1 &
SH
chmod +x "$S2/hook"; rm -f "$S2/o/.orch.lock"
SVC_HOOK="$S2/hook" S2B_OUT="$(SVC_HOOK="$S2/hook" svc_sup stop)"; S2B_RC=$?
[ "$S2B_RC" -ne 0 ] && ok "stop: a controller that returns AFTER the teardown FAILS the verb (restart=always, wrong scope)" \
                    || bad "stop: reported success over a controller that came back — $S2B_OUT"
case "$S2B_OUT" in
  *'AFTER the teardown'*) ok "stop: the warning says the controller returned after the teardown" ;;
  *) bad "stop: failed without naming what it saw — $S2B_OUT" ;;
esac
[ -f "$S2/o/.orch.lock" ] && ok "stop: left the lock in place (its owner was alive — #1761's duplicate)" \
                          || bad "stop: released a lock whose owner was alive"
S2C="$(cat "$S2/o/.orch.lock" 2>/dev/null)"; { [ -n "$S2C" ] && kill -9 "$S2C"; } 2>/dev/null || true

# ── #2402 review round 6 P1: a unit is OURS when its keys.env repoints $O ─────────────────────────
# The unit renders the INSTALLER's $O, and the controller re-sources $ENV_FILE, which may repoint $O —
# both files say so in their own words ("this installer's $O and the controller's can legitimately
# differ"). Ownership read as a bare string comparison against the rendered value therefore called this
# cell's OWN installed, enabled unit ANOTHER state dir's the moment keys.env carried an `O=` line: `stop`
# skipped `systemctl stop`, killed the pid, printed "released lock", and `Restart=always` re-created the
# controller within RestartSec — the "reported stopped, still running" false pass this PR exists to
# remove — while `status` printed "nothing will restart it" over a supervised cell.
say_case "unit ownership survives a keys.env that repoints \$O, and a genuinely foreign unit is still foreign"
S3="$T/svc3"; rm -rf "$S3"; mkdir -p "$S3/units" "$S3/o" "$S3/home" "$S3/repo" "$S3/bin" "$T/no-user-units"
cell_repo "$S3/repo" daniel-ospina/agent-infra || bad "fixture: could not give the svc3 checkout an origin"
printf 'O=%s/o\n' "$S3" > "$S3/home/keys.env"
# the installer rendered ITS OWN $O — a different path from the one keys.env resolves the controller to
cat > "$S3/units/eldato-orchestrator.service" <<SH
[Service]
Environment=CELL_HOME=$S3/home
Environment=ENV_FILE=$S3/home/keys.env
Environment=O=$S3/installer-orchestrator
Restart=always
SH
cat > "$S3/bin/systemctl" <<SH
#!/bin/bash
[ "\${1:-}" = "--user" ] && shift
printf '%s\n' "\$*" >> "$S3/sc.log"
case "\${1:-}" in
  is-enabled) printf 'disabled\n'; exit 1 ;;
  is-active)  printf 'inactive\n'; exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$S3/bin/systemctl"; cp "$L/o/orch-loop.sh" "$S3/o/orch-loop.sh"
svc3_sup() { # <verb>
  PATH="$S3/bin:$PATH" SYSTEMCTL="$S3/bin/systemctl" \
    CONTROLLER_SYSTEM_UNIT_DIR="$S3/units" CONTROLLER_USER_UNIT_DIR="$T/no-user-units" \
    CELL_HOME="$S3/home" ENV_FILE="$S3/home/keys.env" SESSION="svc2402b-$$" O="$S3/o" REPO="$S3/repo" \
    OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" CONTROLLER_STOP_TIMEOUT=3 \
    bash "$SUP" "$1" 2>&1
}
rm -f "$S3/o/.orch.lock"; bash "$S3/o/orch-loop.sh" & S3P=$!
printf '%s\n' "$S3P" > "$S3/o/.orch.lock"; sleep 0.3
: > "$S3/sc.log"
S3_OUT="$(svc3_sup stop)"
# ⛔ THE DISCRIMINATOR IS `systemctl stop`, NOT rc: a kill alone returns 0 over a controller that returns.
grep -qx 'stop eldato-orchestrator.service' "$S3/sc.log" \
  && ok 'stop: addressed the UNIT of a cell whose keys.env repoints $O (the rendered O is not the owner — the resolution is)' \
  || bad "stop: never called 'systemctl stop' — this cell's own unit was read as another state dir's, so Restart=always re-creates the controller this verb just killed (calls: $(tr '\n' '|' < "$S3/sc.log" 2>/dev/null)) — $S3_OUT"
kill -9 "$S3P" 2>/dev/null || true
S3C="$(cat "$S3/o/.orch.lock" 2>/dev/null)"; { [ -n "$S3C" ] && kill -9 "$S3C"; } 2>/dev/null || true
# NEGATIVE CONTROL: the SAME rendered shape, but its env file does NOT resolve to this cell's $O. Ownership
# must stay PROVEN-foreign (the resolution must not become "any unit on the box is ours", which would stop
# another cell's dispatcher).
printf 'OTHER=1\n' > "$S3/home/other-keys.env"
cat > "$S3/units/eldato-orchestrator.service" <<SH
[Service]
Environment=CELL_HOME=$S3/home
Environment=ENV_FILE=$S3/home/other-keys.env
Environment=O=$S3/installer-orchestrator
Restart=always
SH
rm -f "$S3/o/.orch.lock"; : > "$S3/sc.log"
S3N_OUT="$(svc3_sup stop)"; S3N_RC=$?
grep -qx 'stop eldato-orchestrator.service' "$S3/sc.log" \
  && bad "stop: stopped a unit whose env file resolves a DIFFERENT state dir — the widened ownership would stop another cell's controller — $S3N_OUT" \
  || ok 'stop: a unit whose env file resolves another state dir stays FOREIGN and is left alone (the negative control)'
case "$S3N_OUT" in
  *"NOT this one"*) ok 'stop: the foreign unit is NAMED, not silently skipped' ;;
  *) bad "stop: left the foreign unit alone without naming it — $S3N_OUT" ;;
esac
rm -f "$S3/units/eldato-orchestrator.service"
# ── #2402 review round 9 P1: the MIRROR direction — rendered `O` is ours, keys.env says elsewhere ────────
# The arm above pins "rendered ≠ $O, resolves $O". The mirror is just as real and just as damaging:
# `verify_unit` REQUIRES `Environment=O=$O`, so every copy the INSTALLER renders carries the installer's own
# $O while the controller it starts may run in the dir `keys.env` resolves. A supervisor whose $O was pinned
# before an operator repointed keys.env (or whose env file was edited since it started) then read its OWN
# unit as another state dir's: `stop` skipped `systemctl stop`, killed the pid, printed "released lock", and
# `Restart=always` re-created the controller within RestartSec — the same false pass, from the opposite read.
# So ownership is the UNION of the two answers the unit carries about itself, and only a copy that provably
# matches NEITHER stays foreign (the negative control above).
cat > "$S3/units/eldato-orchestrator.service" <<SH
[Service]
Environment=CELL_HOME=$S3/home
Environment=ENV_FILE=$S3/home/other-keys.env
Environment=O=$S3/o
Restart=always
SH
rm -f "$S3/o/.orch.lock"; bash "$S3/o/orch-loop.sh" & S3MP=$!
printf '%s\n' "$S3MP" > "$S3/o/.orch.lock"; sleep 0.3
: > "$S3/sc.log"
S3M_OUT="$(svc3_sup stop)"
grep -qx 'stop eldato-orchestrator.service' "$S3/sc.log" \
  && ok 'stop: a unit that RENDERS this state dir’s O is addressed even when keys.env repoints the controller elsewhere (the union, not the resolution alone)' \
  || bad "stop: called a unit that renders THIS state dir's O foreign — the installer's own copies always render it, so Restart=always re-creates the controller this verb just killed (calls: $(tr '\n' '|' < "$S3/sc.log" 2>/dev/null)) — $S3M_OUT"
kill -9 "$S3MP" 2>/dev/null || true
S3MC="$(cat "$S3/o/.orch.lock" 2>/dev/null)"; { [ -n "$S3MC" ] && kill -9 "$S3MC"; } 2>/dev/null || true
rm -f "$S3/units/eldato-orchestrator.service"
# ── §(l-n) THE UNIT'S OWN `HOME`, AND THE INVOKER'S HOME, DECIDE WHICH UNIT A VERB ADDRESSES ──
# ⛔ TWO DEFECTS MEASURED ON THE ROUND-16 HEAD (review P2 round 17, #2402), both of which this suite was
# BLIND to (mutations that reverted either fix left it at 455/0), and both of which present as the
# "reported stopped, still running" false pass:
#  (1) `env_file_owner_o` evaluated `keys.env` with the CALLER's HOME, so `O=$HOME/o` named the caller's home
#      and a foreign cell's unit read as this cell's own (or this cell's as foreign);
#  (2) the USER unit directory was derived from the RE-POINTED `HOME` (= $CELL_HOME), while the installer
#      writes to the INVOKER's `$HOME/.config/systemd/user` — so with CELL_HOME != HOME every verb looked in a
#      directory no installer writes and reported `supervision: NONE` over an ENABLED unit.
say_case "a unit's keys.env resolving \$HOME uses the UNIT's home, and the user unit dir is the INVOKER's"
S5="$T/svc5"; rm -rf "$S5"; mkdir -p "$S5/units" "$S5/o" "$S5/home" "$S5/uh" "$S5/repo" "$S5/bin" "$S5/invokerhome/.config/systemd/user"
printf 'O=$HOME/o\n' > "$S5/uh/keys.env"
cat > "$S5/units/eldato-orchestrator.service" <<SH
[Service]
Environment=HOME=$S5/uh
Environment=CELL_HOME=$S5/home
Environment=ENV_FILE=$S5/uh/keys.env
Environment=O=$S5/installer-orchestrator
Restart=always
SH
cat > "$S5/bin/systemctl" <<SH
#!/bin/bash
[ "\${1:-}" = "--user" ] && shift
printf '%s\n' "\$*" >> "$S5/sc.log"
case "\${1:-}" in
  is-enabled) printf 'disabled\n'; exit 1 ;;
  is-active)  printf 'inactive\n'; exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$S5/bin/systemctl"; cp "$L/o/orch-loop.sh" "$S5/o/orch-loop.sh"
svc5_sup() { # <verb> [extra env…]
  PATH="$S5/bin:$PATH" SYSTEMCTL="$S5/bin/systemctl" \
    CONTROLLER_SYSTEM_UNIT_DIR="$S5/units" \
    HOME="$S5/invokerhome" CELL_HOME="$S5/home" ENV_FILE="$S5/home/keys.env" \
    SESSION="svc2402c-$$" O="$S5/o" REPO="$S5/repo" OR="daniel-ospina/agent-infra" \
    SCOPE=own HARNESS="" CONTROLLER_STOP_TIMEOUT=3 "$@" 2>&1
}
# (1) the resolution must follow the UNIT's HOME. `status` names the dir a foreign unit supervises.
S5_OUT="$(svc5_sup bash "$SUP" status)"
case "$S5_OUT" in
  *"$S5/uh/o"*) ok "unit HOME: a keys.env spelling O=\$HOME/o resolves against the UNIT's Environment=HOME=" ;;
  *) bad "unit HOME: the resolution did not use the unit's HOME — a foreign cell's unit reads as this cell's (or this cell's as foreign): $S5_OUT" ;;
esac
case "$S5_OUT" in
  *"$S5/invokerhome/o"*) bad "unit HOME: the resolution used the CALLER's HOME — ONE unit file, two owners depending on who runs the verb: $S5_OUT" ;;
  *) ok "unit HOME: and it does NOT use the caller's HOME" ;;
esac
# (2) with CELL_HOME != HOME and NO CONTROLLER_USER_UNIT_DIR, the USER copy must still be FOUND — the installer
# writes it under the INVOKER's home, so a reader deriving it from $CELL_HOME is reading a directory that never
# exists. The unit there is OURS (it renders this state dir), so `status` must not answer `supervision: NONE`.
# ⛔ ITS OWN FIXTURE: arm (1) deliberately leaves a FOREIGN copy in the SYSTEM dir above, and that copy is the
# resolved one — reusing this root would test the system-dir walk, not the invoker-home reader.
S6="$T/svc6"; rm -rf "$S6"; mkdir -p "$S6/system" "$S6/o" "$S6/home" "$S6/repo" "$S6/bin" "$S6/invokerhome/.config/systemd/user"
cat > "$S6/bin/systemctl" <<SH
#!/bin/bash
[ "\${1:-}" = "--user" ] && shift
printf '%s\n' "\$*" >> "$S6/sc.log"
case "\${1:-}" in
  is-enabled) [ -f "$S6/user-enabled" ] && { printf 'enabled\n'; exit 0; }; printf 'disabled\n'; exit 1 ;;
  is-active)  printf 'inactive\n'; exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$S6/bin/systemctl"; cp "$L/o/orch-loop.sh" "$S6/o/orch-loop.sh"; touch "$S6/user-enabled"
cat > "$S6/invokerhome/.config/systemd/user/eldato-orchestrator.service" <<SH
[Service]
Environment=HOME=$S6/invokerhome
Environment=CELL_HOME=$S6/home
Environment=ENV_FILE=$S6/home/keys.env
Environment=O=$S6/o
Restart=always
SH
S6_OUT="$(env -u CONTROLLER_USER_UNIT_DIR PATH="$S6/bin:$PATH" SYSTEMCTL="$S6/bin/systemctl" CONTROLLER_SYSTEM_UNIT_DIR="$S6/system" \
          HOME="$S6/invokerhome" CELL_HOME="$S6/home" ENV_FILE="$S6/home/keys.env" \
          SESSION="svc2402d-$$" O="$S6/o" REPO="$S6/repo" OR="daniel-ospina/agent-infra" \
          SCOPE=own HARNESS="" bash "$SUP" status 2>&1)"
# ⛔ MATCH THE SUPERVISION ROW, NOT A SUBSTRING OF THE WHOLE REPORT: `status` also prints "gh: not installed"
# and "NO RECORD" lines, and a loose match graded an unrelated answer as this arm's verdict.
if grep -q 'supervision:.*NONE' <<<"$S6_OUT"; then
  bad "invoker HOME: the USER unit at the INVOKER's \$HOME/.config/systemd/user was not found (CELL_HOME != HOME) — status claims nothing supervises an ENABLED unit: $S6_OUT"
elif grep -q 'supervision:.*ACTIVE' <<<"$S6_OUT"; then
  ok "invoker HOME: the USER unit is found through the INVOKER's HOME, not the re-pointed \$CELL_HOME"
else
  bad "invoker HOME: status gave no supervision verdict at all for an enabled USER unit: $S6_OUT"
fi

# ── §(m) A STALE LOCK NAMING A PEER CONTROLLER MUST NEVER BE SIGNALLED ─────────────────────────
# $LOCK is data on disk and outlives a `kill -9`, an OOM or a reboot. If the OS RECYCLES that pid to
# a peer lane's controller — the exact argv shape every controller on this box has — then the pid is
# alive, its command line contains `orch-loop.sh`, and a substring read makes it the owner. `stop`
# then TERMs and KILLs another repo's controller. Measured as a P0 in review of #1856: `stop` killed
# a peer controller from a stale lock alone.
say_case "a STALE lock naming a PEER controller is reported, never signalled, and its dead-pid form is released (#1856 review)"
P="$T/peer"; mkdir -p "$P/home" "$P/o" "$P/peer" "$P/bin"
git init -q "$P/repo" 2>/dev/null || bad "fixture: cannot git init $P/repo"
git -C "$P/repo" remote add origin https://github.com/daniel-ospina/agent-infra.git 2>/dev/null \
  || bad "fixture: cannot set the peer checkout's origin"
cat > "$P/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in has-session) exit 1 ;; new-session) exit 0 ;; *) exit 0 ;; esac
SH
chmod +x "$P/bin/tmux"
# A PEER controller: its own state dir, its own orch-loop.sh — a different repo's controller.
cat > "$P/peer/orch-loop.sh" <<'STUB'
#!/bin/bash
trap 'exit 0' TERM INT
while :; do sleep 1; done
STUB
chmod +x "$P/peer/orch-loop.sh"
bash "$P/peer/orch-loop.sh" & PEER=$!
AI1761_PIDS="${AI1761_PIDS:-} $PEER"
# The stale lock: backdated, so the peer demonstrably began AFTER it was written.
printf '%s\n' "$PEER" > "$P/o/.orch.lock"
touch -t "$(date -v-5M +%Y%m%d%H%M.%S 2>/dev/null || date -d '-5 minutes' +%Y%m%d%H%M.%S)" "$P/o/.orch.lock"
own_peer() { # <sub>
  PATH="$P/bin:$PATH" CELL_HOME="$P/home" ENV_FILE="$P/keys.env" SESSION="ai1856-$$" \
    O="$P/o" REPO="$P/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" \
    bash "$SUP" "$1" 2>&1
}
OUT="$(own_peer status)"
case "$OUT" in
  *"pid $PEER"*) bad "status: reported the PEER controller (pid $PEER) as this state dir's owner — $OUT" ;;
  *) ok "status: did not adopt the peer controller named by the stale lock" ;;
esac
OUT="$(own_peer stop)"
kill -0 "$PEER" 2>/dev/null && ok "stop: the PEER controller SURVIVED a stale lock naming it (nothing unasserted was signalled)" \
                            || bad "stop: KILLED the peer controller from a stale lock — the peer is not ours to signal"
[ -e "$P/o/.orch.lock" ] && ok "stop: left the lock in place (a pid we cannot prove dead is not ours to release)" \
                          || bad "stop: released a lock whose named pid is alive"
# The provably-DEAD form: the same lock with a pid that is gone is noise the harness's lock clears.
# (A recycled pid used to make `orch-loop.sh` see a live process and exit 0 SILENTLY; agent-infra#2095
# gave the loop a real identity test — it reclaims a pid that began after the record was written — so
# that case is now handled by the loop itself, and this suite's concern is only that `stop` names what
# it cannot prove.)
kill -9 "$PEER" 2>/dev/null; sleep 0.3
printf '999999\n' > "$P/o/.orch.lock"
OUT="$(own_peer stop)"
case "$OUT" in
  *"released a stale lock"*) ok "stop: released a stale lock whose owner pid is provably gone, and said so" ;;
  *) bad "stop: left a dead-pid lock behind without explaining it — $OUT" ;;
esac
[ -e "$P/o/.orch.lock" ] && bad "stop: the dead-pid lock is still there" || ok "stop: the stale lock is gone"


# ── §(o) SESSION OWNERSHIP, THE OWNED/SEEN SPLIT, AND AN UNREADABLE `ps` (#1856 review) ─────────
# A tmux session name is MACHINE-scoped (`orch` by default) while `$O` is per-REPO, so on a two-repo
# machine "the session exists" is not evidence that THIS state dir's controller is in it. Measured in
# review with a tmux double: repo B's `stop` TERMed repo A's live loop and exited 0 — a foreign
# controller killed by a state dir that could not prove it owned it.
say_case 'session ownership, owned-vs-seen, and an unreadable ps table (#1856 review)'
X="$T/sess"; mkdir -p "$X/home" "$X/oB" "$X/harness" "$X/bin" "$X/repo"
git init -q "$X/repo" 2>/dev/null || bad "fixture: cannot git init $X/repo"
git -C "$X/repo" remote add origin https://github.com/daniel-ospina/agent-infra.git 2>/dev/null || true
cat > "$X/harness/orch-loop.sh" <<'STUB'
#!/bin/bash
trap 'exit 0' TERM INT
while :; do sleep 1; done
STUB
chmod +x "$X/harness/orch-loop.sh"
# The tmux double: the session EXISTS, and kill-session is recorded so "did stop kill it" is answered
# by evidence rather than by the absence of an error.
cat > "$X/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in
  has-session) exit 0 ;;
  kill-session) printf '%s\n' "\$*" >> "$X/killed"; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$X/bin/tmux"
X_RC=0; X_OUT=''
xs() { # <sub> [VAR=value …]
  X_OUT="$(env -u OR "$@" PATH="$X/bin:$PATH" CELL_HOME="$X/home" ENV_FILE="$X/home/keys.env" \
           SESSION="orch" O="$X/oB" REPO="$X/repo" OR="daniel-ospina/agent-infra" SCOPE=own \
           HARNESS="$X/harness" bash "$SUP" "${XS_VERB:-status}" 2>&1)"; X_RC=$?
}
# A controller for the OTHER repo: it runs from the shared harness path and holds NO lock in $O.
bash "$X/harness/orch-loop.sh" & X_PID=$!
AI1761_PIDS="${AI1761_PIDS:-} $X_PID"
sleep 0.5
XS_VERB=stop xs
[ "$X_RC" -ne 0 ] && ok "stop: REFUSES to kill a session it cannot prove it owns (rc=$X_RC)" \
                   || bad "stop: reported success over a session held by a foreign controller — $X_OUT"
case "$X_OUT" in
  *"does NOT belong to this state dir"*) ok "stop: names the reason (the session's controller is not this state dir's)" ;;
  *) bad "stop: does not say why it refused — $X_OUT" ;;
esac
[ -e "$X/killed" ] && bad "stop: KILLED the shared session anyway — $(cat "$X/killed")" \
                   || ok "stop: never called kill-session (no foreign controller was terminated)"
kill -0 "$X_PID" 2>/dev/null && ok "stop: the foreign controller SURVIVED" \
                              || bad "stop: the foreign controller was killed"
# The read that names it must say WHOSE it is not: "RUNNING" alone would attribute another repo's
# work to this queue.
XS_VERB=status xs
case "$X_OUT" in
  *"RUNNING"*"NOT this state dir's"*) ok "status: reports a harness-path controller as NOT this state dir's" ;;
  *"controller: RUNNING (pid $X_PID)"*) bad "status: claimed the foreign controller as this state dir's owner — $X_OUT" ;;
  *) bad "status: neither claimed nor disclaimed the visible controller — $X_OUT" ;;
esac
# …and the POSITIVE direction, so the refusal above is not "stop never kills anything": with a lock
# naming a live $O controller, the session IS this state dir's and is stopped.
rm -f "$X/killed"
cat > "$X/oB/orch-loop.sh" <<'STUB'
#!/bin/bash
trap 'exit 0' TERM INT
while :; do sleep 1; done
STUB
chmod +x "$X/oB/orch-loop.sh"
bash "$X/oB/orch-loop.sh" & X_OWN=$!
AI1761_PIDS="$AI1761_PIDS $X_OWN"
printf '%s\n' "$X_OWN" > "$X/oB/.orch.lock"
sleep 0.5
XS_VERB=stop xs
case "$X_OUT" in
  *"controller stopped"*|*"released lock"*) ok "stop: PROCEEDS when the lock proves this state dir owns a live controller" ;;
  *) bad "stop: refused even with a provable owner — $X_OUT" ;;
esac
grep -q kill-session "$X/killed" 2>/dev/null && ok "stop: killed the session it owns" \
                                            || bad "stop: did not kill the session it owns — $(cat "$X/killed" 2>/dev/null)"
sleep 0.5
kill -0 "$X_OWN" 2>/dev/null && bad "stop: its own controller survived" || ok "stop: its own controller is gone"
kill -0 "$X_PID" 2>/dev/null && ok "stop: the OTHER repo's controller is still untouched" \
                             || bad "stop: killed the other repo's controller while stopping its own"
# ── an unreadable process table is CANNOT-DETERMINE, never STOPPED ────────────────────────────────
# `ps` failing (a truncated PATH, a locked /proc, a denied exec) used to yield an empty read, which is
# indistinguishable from "no controller" — the false-STOPPED class this whole change exists to close.
mkdir -p "$X/badbin"; printf '#!/bin/sh\nexit 1\n' > "$X/badbin/ps"; chmod +x "$X/badbin/ps"
xs_bad() { # <sub> — the session EXISTS, so verbs act on the `has-session` branch
  X_OUT="$(PATH="$X/badbin:$X/bin:$PATH" CELL_HOME="$X/home" ENV_FILE="$X/home/keys.env" \
           SESSION="orch-different-$$" O="$X/oB" REPO="$X/repo" OR="daniel-ospina/agent-infra" \
           SCOPE=own HARNESS="$X/harness" HARNESS_PIN_DIR="$X/pin" HARNESS_PIN_FILE="$X/pin.txt" \
           bash "$SUP" "$1" 2>&1)"; X_RC=$?
}
for verb in status stop; do
  xs_bad "$verb"
  [ "$X_RC" -ne 0 ] && ok "$verb: rc=$X_RC when 'ps' cannot answer (never a silent 0)" \
                    || bad "$verb: exited 0 on an unreadable process table — $X_OUT"
  # THIS verb's refusal, by a suffix unique to the UNREADABLE-READ case: "cannot read the process
  # table" appears 14 times in the supervisor, and the short forms are not unique either — stop's
  # "nothing provable" refusal also says "refusing to kill a session", so a trimmed suffix matched a
  # fail-open mutation (measured: it stayed green). Within one verb the two reads are a redundant
  # pair carrying the SAME message, so which one fired is not — and need not be — distinguished.
  case "$verb:$X_OUT" in
    status:*"refusing to report a controller state from an unreadable read"*) ok "status: names the unreadable read it refused on" ;;
    stop:*"refusing to kill a session on an unreadable read"*) ok "stop: names the unreadable read it refused on" ;;
    *) bad "$verb: does not name the unreadable read it refused on — $X_OUT" ;;
  esac
done
# `start` has TWO unreadable-`ps` guards, and they are DIFFERENT refusals that share a prefix. Each
# must be asserted by its own suffix, because a prefix match cannot tell them apart: mutating one
# pair alone would leave one arm green (measured — the first version of this block did exactly that).
# (1) the `has-session` branch: "the session exists" must not become "it is running" over a read
#     that failed, which is the false-RUNNING answer that makes an operator skip a stop.
xs_bad start
[ "$X_RC" -ne 0 ] && ok "start: rc=$X_RC on an unreadable table in the has-session branch" \
                  || bad "start: answered 'already running' from an unreadable process table — $X_OUT"
case "$X_OUT" in
  *"refusing to answer 'already running'"*) ok "start: names the unreadable read instead of claiming it is running" ;;
  *) bad "start: does not name the unreadable read it refused on — $X_OUT" ;;
esac
# (2) the pre-launch pair: with NO session, `start` must not launch a SECOND controller onto a queue
#     whose first controller it cannot see (#1761 — the duplicate this change exists to close). The
#     double below answers `has-session` 1 and everything else 0, so this verb reaches that pair.
mkdir -p "$X/badbin2"
printf '#!/bin/sh\ncase "$1" in has-session) exit 1 ;; *) exit 0 ;; esac\n' > "$X/badbin2/tmux"
chmod +x "$X/badbin2/tmux"
xs_bad2() { # <sub> — the session does NOT exist, so `start` takes its pre-launch path
  X_OUT="$(PATH="$X/badbin:$X/badbin2:$X/bin:$PATH" CELL_HOME="$X/home" ENV_FILE="$X/home/keys.env" \
           SESSION="orch-different-$$" O="$X/oB" REPO="$X/repo" OR="daniel-ospina/agent-infra" \
           SCOPE=own HARNESS="$X/harness" HARNESS_PIN_DIR="$X/pin" HARNESS_PIN_FILE="$X/pin.txt" \
           bash "$SUP" "$1" 2>&1)"; X_RC=$?
}
xs_bad2 start
[ "$X_RC" -ne 0 ] && ok "start: rc=$X_RC on an unreadable table before launching (no second controller)" \
                  || bad "start: launched with an unreadable process table — $X_OUT"
case "$X_OUT" in
  *"refusing to start on an unreadable read"*) ok "start: the pre-launch refusal names the unreadable read" ;;
  *) bad "start: the pre-launch refusal does not name the unreadable read — $X_OUT" ;;
esac
# (3) `apply` REPLACES the machine's shared harness tree, so it carries its own refusal for the same
#     reason: a controller is running the code it would overwrite. Its guard precedes its tmux check.
xs_bad apply
[ "$X_RC" -ne 0 ] && ok "apply: rc=$X_RC on an unreadable table (never replaces a harness tree blind)" \
                  || bad "apply: replaced the harness tree on an unreadable process table — $X_OUT"
case "$X_OUT" in
  *"refusing to replace the harness tree"*) ok "apply: names the unreadable read it refused on" ;;
  *) bad "apply: does not name the unreadable read — $X_OUT" ;;
esac
kill -9 "$X_PID" 2>/dev/null; wait "$X_PID" 2>/dev/null

# ── §(p) THE TWO PINNED MIRRORS MUST NOT DRIFT (#1856 review) ───────────────────────────────────
# cloud-cell-supervisor.sh cannot source scripts/lib/pid-identity.sh (it is deployed STANDALONE into a
# cell's harness), so it carries `_proc_start_epoch`/`_proc_began_after` as pinned MIRRORS of
# `pid_start_epoch`/`pid_began_after`. Two copies of a timing predicate is how the fleet ends up with
# two different slacks — the divergence #1178 exists to prevent. Bodies are compared with the names
# normalised, so a change made to one copy alone reddens this arm.
say_case "the pinned pid-identity mirrors do not drift from scripts/lib/pid-identity.sh (#1178)"
PIB="$(dirname "$SUP")/lib/pid-identity.sh"
if [ -f "$PIB" ]; then
  # ⛔ NEVER SOURCE the supervisor to read its functions: it is a SCRIPT, so sourcing it runs its
  # entry point (which would start reading keys, tmux and the registry inside this arm). The text is
  # extracted instead — and that is also the more honest check, because the duplication IS text.
  extract_fn() { # <file> <name>  → the whole `name() { … }` block
    awk -v n="$2" 'index($0, n"() {")==1 {p=1} p{print} p && /^}$/{exit}' "$1"
  }
  norm() {
    sed -e 's/_proc_start_epoch/FN_START/g' -e 's/_proc_began_after/FN_AFTER/g' \
        -e 's/pid_start_epoch/FN_START/g'   -e 's/pid_began_after/FN_AFTER/g' \
        -e 's/LOCK_START_SLACK_SECONDS/SLACK/g' -e 's/PID_START_SLACK_SECONDS/SLACK/g' \
        -e 's/[[:space:]]\+$//' -e '/^[[:space:]]*$/d' \
        -e '/^[[:space:]]*#/d'
  }
  SUP_BODY="$( { extract_fn "$SUP" _proc_start_epoch; extract_fn "$SUP" _proc_began_after; } | norm )"
  LIB_BODY="$( { extract_fn "$PIB" pid_start_epoch;    extract_fn "$PIB" pid_began_after;    } | norm )"
  if [ -n "$SUP_BODY" ] && [ -n "$LIB_BODY" ] && [ "$SUP_BODY" = "$LIB_BODY" ]; then
    ok "the mirror's CODE is identical to the library's (names + slack normalised, comments excluded)"
  else
    bad "the supervisor's pid-identity mirror has DRIFTED from $PIB"
    diff <(printf '%s\n' "$LIB_BODY") <(printf '%s\n' "$SUP_BODY") | sed 's/^/      /' | head -20
  fi
  # The constants can drift independently of the bodies.
  slack_of() { grep -oE '[0-9]+' <<<"$1" | tail -1; }
  sup_slack="$(slack_of "$(sed -n 's/^\(LOCK_START_SLACK_SECONDS=.*\)/\1/p' "$SUP" | head -1)")"
  lib_slack="$(slack_of "$(sed -n 's/^\(PID_START_SLACK_SECONDS=.*\)/\1/p' "$PIB" | head -1)")"
  [ -n "$sup_slack" ] && [ "$sup_slack" = "$lib_slack" ] \
    && ok "the two slack constants agree ($sup_slack s)" \
    || bad "slack drifted: supervisor=${sup_slack:-<absent>} library=${lib_slack:-<absent>}"
else
  bad "scripts/lib/pid-identity.sh is missing next to the supervisor — the mirrors cannot be checked"
fi


# ── §(p3) THE PIN-CLEANLINESS PREDICATE MUST NOT DRIFT (#2319 review, round 4) ────────────────────
# `pin_dirty` answers "is the pinned harness dir the bytes the commit carries". THREE files read it: the
# runtime resolver (scripts/harness-exec.sh, which sources scripts/lib/box.sh), this supervisor's DRIFT
# check + provenance stamp, and the installer's provenance stamp. Round 4 found the supervisor and the
# installer still asking the WEAKER question (`git status --porcelain`), so an IGNORED file inside the
# pin made `check` report no drift and `apply` take "unchanged" over a tree `harness-exec.sh` refuses to
# start — an instrument certifying the exact state it exists to catch. The bodies are compared with
# comments excluded (the duplication IS text), and the semantics are then RUN, not assumed.
say_case "the pin-cleanliness predicate is ONE body in three files, and it still answers the same way (§p3)"
PINLIB="$(dirname "$SUP")/lib/box.sh"
PINSH="$(dirname "$SUP")/orchestrator-harness/install.sh"
extract_pin() { awk 'index($0, "pin_dirty() {")==1 {p=1} p{print} p && /^}$/{exit}' "$1"; }
strip_c() { sed -e 's/[[:space:]]\+$//' -e '/^[[:space:]]*$/d' -e '/^[[:space:]]*#/d'; }
if [ -f "$PINLIB" ] && [ -f "$PINSH" ]; then
  LP="$(extract_pin "$PINLIB" | strip_c)"
  SP="$(extract_pin "$SUP" | strip_c)"
  IP="$(extract_pin "$PINSH" | strip_c)"
  if [ -n "$LP" ] && [ -n "$SP" ] && [ -n "$IP" ] && [ "$LP" = "$SP" ] && [ "$LP" = "$IP" ]; then
    ok "pin_dirty: the supervisor's and the installer's mirrors are IDENTICAL to scripts/lib/box.sh"
  else
    bad "pin_dirty has DRIFTED between lib/box.sh, cloud-cell-supervisor.sh and install.sh"
    diff <(printf '%s\n' "$LP") <(printf '%s\n' "$SP") | sed 's/^/      sup: /' | head -10
    diff <(printf '%s\n' "$LP") <(printf '%s\n' "$IP") | sed 's/^/      ins: /' | head -10
  fi
  # BEHAVIOUR, not just text. The SUPERVISOR's copy is written to a file and sourced in a subshell —
  # never by sourcing the supervisor itself, which would run its entry point inside this arm.
  if [ -n "$SP" ]; then
    PD="$T/pin-dirty-mirror.sh"; printf '%s\n' "$SP" > "$PD"
    PD_TREE="$T/pdtree"; ai_init_repo "$PD_TREE"
    printf 'tmp/\n' > "$PD_TREE/.gitignore"
    printf 'keep\n' > "$PD_TREE/tracked.sh"
    git -C "$PD_TREE" add .gitignore tracked.sh >/dev/null 2>&1
    git -C "$PD_TREE" commit -q -m pinned >/dev/null 2>&1
    pd_run() { bash -c '. "$1"; shift; pin_dirty "$@"' _ "$PD"; }
    pd_run_c() { bash -c '. "$1"; shift; pin_dirty "$@"' _ "$PD" "$PD_TREE" .; }
    pd_run_c >/dev/null 2>&1; case $? in 0) ok "pin_dirty (supervisor copy): a clean pin is CLEAN" ;; *) bad "pin_dirty (supervisor copy): a clean pin was not CLEAN" ;; esac
    mkdir -p "$PD_TREE/tmp"; printf 'hotfix\n' > "$PD_TREE/tmp/x.sh"
    pd_run_c >/dev/null 2>&1; case $? in 1) ok "pin_dirty (supervisor copy): a GITIGNORED hotfix is DIRTY (the state \`apply\` used to call unchanged)" ;; *) bad "pin_dirty (supervisor copy): a gitignored hotfix did not read as DIRTY" ;; esac
    rm -rf "$PD_TREE/tmp"; printf 'x\n' > "$PD_TREE/.DS_Store"
    pd_run_c >/dev/null 2>&1; case $? in 0) ok "pin_dirty (supervisor copy): a .DS_Store dropping is TOLERATED (one Finder visit must not brick a cell)" ;; *) bad "pin_dirty (supervisor copy): a .DS_Store refused the pin" ;; esac
    rm -f "$PD_TREE/.DS_Store"
    # ⛔ THE PRODUCTION CONVENTION: both instruments pass the harness SUBDIR, not the toplevel, and
    # porcelain prints TOP-relative paths — so the tolerance must be tested through a subdir call too,
    # or it can be dead in the instruments while alive in the runtime (review round 5: it WAS).
    mkdir -p "$PD_TREE/scripts/orchestrator-harness"
    : > "$PD_TREE/scripts/orchestrator-harness/.gitkeep"
    git -C "$PD_TREE" add scripts/orchestrator-harness/.gitkeep >/dev/null 2>&1
    git -C "$PD_TREE" commit -q -m subdir >/dev/null 2>&1
    printf 'x\n' > "$PD_TREE/scripts/orchestrator-harness/.DS_Store"
    pd_run_sub() { bash -c '. "$1"; shift; pin_dirty "$@"' _ "$PD" "$PD_TREE/scripts/orchestrator-harness" .; }
    pd_run_sub >/dev/null 2>&1; case $? in 0) ok "pin_dirty (supervisor copy): a .DS_Store in the HARNESS SUBDIR is tolerated — the callers' real convention" ;; *) bad "pin_dirty (supervisor copy): a .DS_Store in the harness subdir refused the pin — the tolerance is dead where it is needed" ;; esac
    rm -f "$PD_TREE/scripts/orchestrator-harness/.DS_Store"
    # ⛔ A TRACKED file named like a dropping IS part of the pin: modifying it must read DIRTY. Tolerating
    # by NAME alone made a rewritten tracked `._x` read CLEAN (review round 5).
    printf 'tracked\n' > "$PD_TREE/scripts/orchestrator-harness/._x"
    git -C "$PD_TREE" add scripts/orchestrator-harness/._x >/dev/null 2>&1
    git -C "$PD_TREE" commit -q -m dropping-name >/dev/null 2>&1
    printf 'MUTATED\n' > "$PD_TREE/scripts/orchestrator-harness/._x"
    pd_run_sub >/dev/null 2>&1; case $? in 1) ok "pin_dirty (supervisor copy): a MODIFIED tracked '._x' is DIRTY (the name is not the property)" ;; *) bad "pin_dirty (supervisor copy): a modified tracked '._x' read CLEAN" ;; esac
    git -C "$PD_TREE" checkout -- scripts/orchestrator-harness/._x >/dev/null 2>&1 || true
  fi
else
  bad "§(p3): $PINLIB or $PINSH is missing, so the pin_dirty mirrors cannot be compared"
fi


# ── §(p2) AN OCTAL-LOOKING AGE AND A SECOND OWNERSHIP PREDICATE (#1856 review) ────────────────────
# (a) etime ZERO-PADS, and `$((08 * 3600))` is a bash ERROR — "value too great for base". A live
#     controller's age hits an 08/09 field a few percent of the time, and a failed age used to read as
#     "began before the fence" = "this pid IS the owner". The stub prints exactly that age.
say_case "an 08/09 age field is readable in BOTH copies, and one predicate owns 'is this the lock's controller'"
mkdir -p "$T/octal"
cat > "$T/octal/ps" <<'EOS'
#!/bin/bash
case "$*" in *etime*) printf '08:31\n'; exit 0 ;; esac
exec /bin/ps "$@"
EOS
chmod +x "$T/octal/ps"
octal_epoch() { # <file> <function>
  ( . "$(dirname "$SUP")/lib/pid-identity.sh" 2>/dev/null
    set +u
    eval "$(extract_fn "$1" "$2")" 2>/dev/null || exit 1
    PS_BIN="$T/octal/ps" "$2" $$ )
}
LIB_E="$(octal_epoch "$(dirname "$SUP")/lib/pid-identity.sh" pid_start_epoch)"
SUP_E="$(octal_epoch "$SUP" _proc_start_epoch)"
case "$LIB_E" in ''|*[!0-9]*) bad "pid_start_epoch: an '08:31' age is UNREADABLE (rc/''=${LIB_E:-<empty>}) — an octal parse error, which the fence reads as ownership" ;;
                 *) ok "pid_start_epoch: parses an '08:31' age as decimal (epoch $LIB_E)" ;; esac
case "$SUP_E" in ''|*[!0-9]*) bad "_proc_start_epoch (the standalone mirror): an '08:31' age is UNREADABLE" ;;
                 *) ok "_proc_start_epoch (the standalone mirror): parses '08:31' as decimal too" ;; esac

# (b) ONE rule for "is this pid the lock's controller". The registry predicate used to accept ANY argv
#     token ending in orch-loop.sh, so `bash -c "sleep 300; /abs/orch-loop.sh"` — a NON-controller —
#     was blessed as the owner by check/status and persisted into the durable registry by start_cell,
#     while the shipped supervisor said STOPPED for the same pid.
P2R="$T/pred"; mkdir -p "$P2R"
printf '#!/bin/bash\nsleep 30\n' > "$P2R/orch-loop.sh"
bash "$P2R/orch-loop.sh" & P2_TRUE=$!
bash -c "sleep 30; $P2R/orch-loop.sh" & P2_FAKE=$!
AI1761_PIDS="${AI1761_PIDS:-} $P2_TRUE $P2_FAKE"
sleep 0.4
pred() { ( . "$(dirname "$SUP")/lib/orchestrator-registry.sh"; registry_pid_is_controller "$1" ); }
pred "$P2_TRUE" && ok "registry: ACCEPTS a real 'bash …/orch-loop.sh' invocation" \
                || bad "registry: rejected a genuine controller invocation"
pred "$P2_FAKE" && bad "registry: accepted a NON-controller ('bash -c …; /abs/orch-loop.sh') as the lock owner — the supervisor says STOPPED for it" \
                || ok "registry: REJECTS the bash -c shape the supervisor also rejects (one rule, both surfaces)"
# ⛔ AND NOT A SUPERSET: `${2##*/}` = `orch-loop.sh` is the whole rule. An arm that accepted any path
# ENDING in `orch-loop.sh` claimed `/abs/foo-orch-loop.sh` — a non-controller — while the supervisor
# answered STOPPED for it (#1856 review).
printf '#!/bin/bash\nsleep 30\n' > "$P2R/foo-orch-loop.sh"
bash "$P2R/foo-orch-loop.sh" & P2_LOOK=$!
AI1761_PIDS="${AI1761_PIDS:-} $P2_LOOK"
sleep 0.4
pred "$P2_LOOK" && bad "registry: accepted '/abs/foo-orch-loop.sh' — a path only ENDING in the script name, which the supervisor rejects" \
              || ok "registry: REJECTS a basename that merely ends in 'orch-loop.sh' (not a superset of the supervisor)"
kill -9 "$P2_LOOK" 2>/dev/null; wait "$P2_LOOK" 2>/dev/null
kill -9 "$P2_TRUE" "$P2_FAKE" 2>/dev/null; wait "$P2_TRUE" "$P2_FAKE" 2>/dev/null

# ── §(q) AN UNDATABLE PID IS NOT AN OWNER, AND "SEEN" IS NOT "ALREADY RUNNING" (#1856 review) ───
# Two shapes of the same mistake, both reproduced in review:
#   (a) `_proc_began_after` returned 1 for BOTH "began before" and "cannot tell", and the lock
#       predicate reads 1 as "this pid is the owner" — so on any box where the etime read fails
#       (`PS_BIN` shim, a ps without `-o etime`), a stale lock naming a PEER controller became the
#       owner and `stop` signalled it;
#   (b) `start` answered rc=0 "already running" for a state dir that started NOTHING, because a
#       controller for another repo was visible on the shared harness path — a success report for a
#       repo that is not running, naming a `stop` that the same state dir refuses.
say_case "an undatable lock owner is not signalable, and a foreign controller is not 'already running' (#1856 review)"
Y="$T/undatable"; mkdir -p "$Y/home" "$Y/o" "$Y/peer" "$Y/bin" "$Y/etime"
git init -q "$Y/repo" 2>/dev/null || bad "fixture: cannot git init $Y/repo"
git -C "$Y/repo" remote add origin https://github.com/daniel-ospina/agent-infra.git 2>/dev/null || true
cat > "$Y/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in has-session) exit 1 ;; new-session) : > "$Y/started"; exit 0 ;; *) exit 0 ;; esac
SH
chmod +x "$Y/bin/tmux"
cat > "$Y/peer/orch-loop.sh" <<'STUB'
#!/bin/bash
trap 'exit 0' TERM INT
while :; do sleep 1; done
STUB
chmod +x "$Y/peer/orch-loop.sh"
bash "$Y/peer/orch-loop.sh" & Y_PEER=$!
AI1761_PIDS="${AI1761_PIDS:-} $Y_PEER"
sleep 0.5
# A lock that names the PEER, written BEFORE the peer began: the recycled/shared-lock shape the
# fence exists for. The peer is a live orch-loop.sh invocation, so only the AGE can exclude it.
printf '%s\n' "$Y_PEER" > "$Y/o/.orch.lock"
touch -t "$(date -v-5M +%Y%m%d%H%M.%S 2>/dev/null || date -d '-5 minutes' +%Y%m%d%H%M.%S)" "$Y/o/.orch.lock"
cat > "$Y/etime/ps" <<'EOS'
#!/bin/bash
# The table answers; the AGE does not — a ps without `-o etime`, or a PS_BIN shim.
case "$*" in *etime*) exit 1 ;; esac
exec /bin/ps "$@"
EOS
chmod +x "$Y/etime/ps"
y_run() { # <verb> [VAR=value …]
  Y_OUT="$(env -u OR "$@" PATH="$Y/bin:$PATH" CELL_HOME="$Y/home" ENV_FILE="$Y/keys.env" \
           SESSION="ai1856-undate-$$" O="$Y/o" REPO="$Y/repo" OR="daniel-ospina/agent-infra" \
           SCOPE=own HARNESS="$Y/peer" bash "$SUP" "${Y_VERB:-status}" 2>&1)"; Y_RC=$?
}
Y_VERB=stop PS_BIN="$Y/etime/ps" y_run
[ "$Y_RC" -ne 0 ] && ok "stop: refuses when the lock's owner pid cannot be DATED (rc=$Y_RC)" \
                  || bad "stop: acted on an undatable pid — $Y_OUT"
kill -0 "$Y_PEER" 2>/dev/null && ok "stop: the undatable peer SURVIVED (an undatable pid is not ours)" \
                              || bad "stop: KILLED the peer from a pid it could not date"
# (non-vacuity: with a READABLE age the same lock is correctly excluded and stop says so)
Y_VERB=stop y_run
kill -0 "$Y_PEER" 2>/dev/null && ok "control: with a readable age the peer is excluded and survives" \
                              || bad "control: the peer was killed even with a readable age"
# (b) start must not answer success for a repo that started nothing. This state dir has no lock and
# no $O/orch-loop.sh; the peer runs from the harness path this machine shares.
Y_VERB=start y_run
[ "$Y_RC" -ne 0 ] && ok "start: REFUSES (rc=$Y_RC) when only a FOREIGN harness-path controller is visible" \
                  || bad "start: reported success for a repo that started nothing — $Y_OUT"
case "$Y_OUT" in
  *"not provably this state dir's"*) ok "start: says the visible controller is not provably this state dir's" ;;
  *) bad "start: does not say why it refused — $Y_OUT" ;;
esac
[ -f "$Y/started" ] && bad "start: created a session anyway" || ok "start: created no session"
kill -9 "$Y_PEER" 2>/dev/null; wait "$Y_PEER" 2>/dev/null

# ── §(n) the disk reaper's pass record is REPORTED, and failure is never silence (#2032) ────────
say_case "status reports the scheduled disk reaper's last pass, and a failed/absent pass is a warning (#2032)"
DR="$T/diskreaper"; mkdir -p "$DR/home/.pi/agent/state" "$DR/o/state" "$DR/repo"
git init -q "$DR/repo" 2>/dev/null || bad "fixture: cannot git init $DR/repo"
dr_sup() { # the SAME supervisor, pointed at this fixture's state dir
  HOME="$DR/home" CELL_HOME="$DR/home" ENV_FILE="$DR/keys.env" SESSION="ai2004-$$" \
    O="$DR/o" REPO="$DR/repo" DISK_REAPER_STATE_DIR="$DR/home/.pi/agent/state" \
    bash "$SUP" status 2>&1
}
# (1) installed but never run: absence must be a ⛔, not a blank line that reads as health
rm -f "$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"DISK REAPER HAS NEVER RUN"*) ok "status: a reaper that never ran is reported, not omitted" ;;
  *) bad "status: no warning for a reaper that never ran — $OUT" ;;
esac
# (2) a good pass: success is stated WITH the bytes freed, per class
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=1234\nfreed_mb_uv=1000\nfreed_mb_venv=210\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\ndetail=ok\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"disk reaper: last pass"*"freed 1234MB"*) ok "status: reports the last pass and the bytes it freed" ;;
  *) bad "status: does not report the reclaimed bytes — $OUT" ;;
esac
case "$OUT" in
  *"uv=1000MB venv=210MB worktree=24MB"*) ok "status: breaks the reclaim down per class" ;;
  *) bad "status: does not break the reclaim down — $OUT" ;;
esac
# (2b) an UNMEASURED class keeps its word and gets NO unit — `unmeasuredMB` would read as a byte count
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=210\nfreed_mb_uv=unmeasured\nfreed_mb_venv=210\nfreed_mb_worktree=unmeasured\nfreed_mb_unmeasured=uv,worktree\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\ndetail=df could not measure the reclaim for: uv, worktree (not a measured zero)\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"uv=unmeasured venv=210MB worktree=unmeasured"*) ok "status: an unmeasured class keeps its word and its unit-less form" ;;
  *) bad "status: an unmeasured class is not rendered correctly — $OUT" ;;
esac
case "$OUT" in
  *"unmeasuredMB"*) bad "status: a non-numeric value was given a byte unit — $OUT" ;;
  *) ok "status: never bolts a unit onto a non-numeric value" ;;
esac
# (3) a failed pass: the ⛔ line names the class that failed, so the operator knows what did not run
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=0\nrc=3\nclasses=uv,venv,worktree\nfreed_mb=8\nfreed_mb_uv=0\nfreed_mb_venv=8\nfreed_mb_worktree=0\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=fail-closed\ndetail=pi-reap-worktrees.sh exited 3\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"DISK REAPER NOT HEALTHY"*"worktree"*) ok "status: a failed pass is a ⛔ that names the failed class" ;;
  *) bad "status: a failed pass is not surfaced — $OUT" ;;
esac
case "$OUT" in
  *"worktree=fail-closed"*) ok "status: the per-class verdict is printed, not summarised away" ;;
  *) bad "status: the failed class is not named — $OUT" ;;
esac
# (3b) ⛔ THE INCIDENT SHAPE: an ineffective reap EXITS 0 by design, so `ok=1 rc=0 verdict_worktree=ok`
# is the CORRECT exit-code reading of the exact pass #3041 was read from — `worktree=<MB>` and nothing
# else was that pass's misleading sentence. The reaper records the real answer separately as
# `delegate_verdict_worktree=`, and a field the reader does not print does not exist.
# ⛔ ORDERING IS LOAD-BEARING: these legs REWRITE the status file above, so they must run AFTER every
# assertion that reads the previous pass's record (the first draft was inserted mid-block and silently
# invalidated the `worktree=fail-closed` case).
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=24\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\ndelegate_verdict_worktree=reap-ineffective\ndetail=ok\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"disk reaper: last pass"*"worktree=24MB"*"worktree-delegate=reap-ineffective"*) \
    ok "status: the HEALTHY line carries the delegate's verdict beside the exit-code reading" ;;
  *) bad "status: an ineffective reap on a healthy pass still reads as plain ok — $OUT" ;;
esac
# (3c) …and it does NOT bolt the note onto a genuinely healthy cell (no noise for `ok`/absent).
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=24\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\ndelegate_verdict_worktree=ok\ndetail=ok\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"worktree-delegate="*) bad "status: a healthy delegate verdict still grew a note — $OUT" ;;
  *) ok "status: a healthy cell gains no delegate note (the field is printed only when it informs)" ;;
esac
# (3d) ⛔ THE SILENT SET MUST BE THE BENIGN SET, NOT AN "OK-LIKE" SET (#3058 review, P2). The delegate
# vocabulary is `dry-run|reclaimed|idle|reap-ineffective|unmeasured` (pi-reap-worktrees.sh:642) plus
# `mixed` at the entry point. THREE of those are a healthy pass and NONE of them may carry the ⛔:
# `dry-run` is the SHIPPED DEFAULT (disk-reaper.sh:167) — so an ok-like silent set painted
# `⛔ worktree-delegate=dry-run` onto every pass of every cell that had not armed the reaper — and
# `idle` is the ordinary reading of an armed pass with nothing to reclaim. The ⛔ is the alarm channel,
# so a ⛔ on a healthy cell is exactly what trains the operator to skip the one line that must be read.
# Both polarities are pinned here: benign => silent, alarm-or-unrecognised => ⛔ (fail-loud, so a NEW
# verdict added to the reaper and not taught to this reader is surfaced rather than swallowed).
# ⛔ `mixed-benign` IS IN THE BENIGN LOOP AND MUST STAY THERE (#3058 review, P1): it is the entry
# point's spelling for "two repos with ORDINARY answers that differ" (one reclaimed, one idle) — the
# everyday shape of a multi-repo cell — and the aggregator has already lifted any alarm answer out of
# it before the token exists. `mixed` is the alarm spelling (two answers of the alarm class) and stays
# in the alarm loop below.
for _dv_benign in dry-run idle reclaimed ok '?' not-run mixed-benign; do
  printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=%s\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=24\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\ndelegate_verdict_worktree=%s\ndetail=ok\n' \
    "$(date +%s)" "$([ "$_dv_benign" = dry-run ] && printf dry-run || printf apply)" "$_dv_benign" \
    >"$DR/home/.pi/agent/state/disk-reaper.status"
  OUT="$(dr_sup)"
  case "$OUT" in
    *"worktree-delegate="*) bad "status: the BENIGN delegate verdict '$_dv_benign' grew a ⛔ note — $OUT" ;;
    *"disk reaper: last pass"*) ok "status: the BENIGN delegate verdict '$_dv_benign' prints no ⛔ note, and the pass line is still there" ;;
    *) bad "status: the healthy pass line vanished for delegate verdict '$_dv_benign' — $OUT" ;;
  esac
done
for _dv_alarm in reap-ineffective unmeasured mixed unlisted-new-verdict; do
  printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=24\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\ndelegate_verdict_worktree=%s\ndetail=ok\n' \
    "$(date +%s)" "$_dv_alarm" \
    >"$DR/home/.pi/agent/state/disk-reaper.status"
  OUT="$(dr_sup)"
  case "$OUT" in
    *"⛔ worktree-delegate=$_dv_alarm"*) ok "status: the ALARM delegate verdict '$_dv_alarm' is printed with the ⛔ (fail-loud)" ;;
    *) bad "status: the ALARM delegate verdict '$_dv_alarm' was swallowed — $OUT" ;;
  esac
done
# (3e) ⛔ THE TWO NEWER CLASSES' VERDICTS ARE THE OTHER ROUTE TO A SILENT PASS (#3057 review, P1).
# `verdict_runner_work` / `verdict_duplicate_install` are `partial`/`abstained` on a pass that EXITS 0 by
# decision (the RECORD is the alarm channel), so the healthy arm (`_drc -eq 0`) is the ONLY arm that can
# carry them — and a note built with the WRONG SHELL FORM never prints there at all. This arm was
# MEASURED MISSING: the first version wrote `$(_dr_cls_all)` — a COMMAND SUBSTITUTION of a VARIABLE — so
# every `status` on a healthy cell emitted `_dr_cls_all: command not found` and an
# `unmeasurable_runner_work=1` census reached no operator surface, while the alarm arms further down
# still looked right (they use `${_dr_rw:-?}`, not this note). ⛔ ASSERT THE NOTE, not just the pass line:
# a case that only matched `disk reaper: last pass` passes with the note absent, which is exactly how
# this stayed green.
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=24\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\nverdict_runner_work=partial\nunmeasurable_runner_work=1\ndelegate_verdict_worktree=ok\ndetail=ok\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"disk reaper: last pass"*"⚠️ runner-work=partial unmeasurable=1"*) \
    ok "status: the HEALTHY line carries a non-ok runner-work verdict AND its unreadable tally" ;;
  *) bad "status: a partial runner-work census reached no operator surface — $OUT" ;;
esac
case "$OUT" in
  *"command not found"*) bad "status: the class note runs as a COMMAND, so it never prints — $OUT" ;;
  *) ok "status: the class note is a variable expansion, so stderr stays clean" ;;
esac
# …and the benign spelling stays SILENT, so this is not a note painted onto every pass of every cell
# (the alarm-fatigue arm (3d) pins for the delegate; the same rule applies to the class verdicts).
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv,venv,worktree\nfreed_mb=24\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=24\ncandidates_uv=0\nverdict_uv=ok\nverdict_venv=ok\nverdict_worktree=ok\nverdict_runner_work=ok\nunmeasurable_runner_work=0\ndelegate_verdict_worktree=ok\ndetail=ok\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"runner-work="*) bad "status: an ok runner-work verdict still grew a note — $OUT" ;;
  *"disk reaper: last pass"*) ok "status: an ok runner-work verdict gains no note (the pass line is still there)" ;;
  *) bad "status: the healthy pass line vanished for an ok runner-work verdict — $OUT" ;;
esac
# ⛔ THE PAIRED ASSERTION LIVES ABOVE, IMMEDIATELY AFTER BLOCK (3)'s OWN `OUT`, and it must stay
# there: blocks (3b)/(3c) each REWRITE `disk-reaper.status` and reassign `OUT`, so an assertion left
# down here reads (3c)'s healthy record — which never prints `verdict_worktree=` at all — and the
# fail-closed property silently stops being tested while still claiming to be (#3058 review).
# (3b) a DEFERRAL (rc=6) is NOT a failure on the operator's surface. The record keeps ok=0 and
# `--print-status` still exits 3 (this verb's own exit code comes from the DOCTOR's status, so the
# headline is the channel here — which is why it must be honest and must not go quiet), but it must not
# say "NOT HEALTHY" for the routine busy-cell state: that is the alarm-fatigue defect the unit's
# `SuccessExitStatus=0 6` and the armed prune's benign set were widened for. No test covered rc=6 here
# before (only rc=3 and stale). The record is FRESH, so this is the ⏸ arm; (3c) below covers the case
# that matters more — a deferral whose timer has since died.
printf 'epoch=%s\niso=2026-10-18T17:00:00Z\nmode=apply\nok=0\nrc=6\nclasses=uv,venv,worktree\nfreed_mb=0\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=0\ncandidates_uv=0\nverdict_uv=deferred\nverdict_venv=ok\nverdict_worktree=ok\ndetail=pi-cache-reap.sh exited 7\n' "$(date +%s)" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"DISK REAPER DEFERRED"*) ok "status: a deferral (rc=6) reads as DEFERRED, not as a failure" ;;
  *) bad "status: a deferral is not distinguished from a failure — $OUT" ;;
esac
case "$OUT" in
  *"DISK REAPER NOT HEALTHY"*) bad "status: a deferral still prints the ⛔ NOT HEALTHY headline — $OUT" ;;
  # the surface prints the per-class line as `uv=deferred` (not the record's `verdict_uv=` key), which is
  # the same vocabulary the failed-class arm above asserts — the two arms must not disagree about it
  *"uv=deferred"*) ok "status: and the deferred class is named" ;;
  *) bad "status: the deferred class is not named — $OUT" ;;
esac

# (3c) ⛔ A STALE DEFERRAL IS NOT A PAUSE. rc=6 implies ok=0, and `print_status` only computes `stale`
# when ok=1 — so without a freshness bound a reaper whose timer DIED after one deferred pass would print
# "⏸ deferred" for ever, and ⏸ is exactly the symbol an operator has been trained to skip. Measured
# before the fix: a 3-day-old rc=6 record printed ⏸, with no age, and nothing exited non-zero.
printf 'epoch=%s\niso=2026-10-16T00:00:00Z\nmode=apply\nok=0\nrc=6\nclasses=uv,venv,worktree\nfreed_mb=0\nfreed_mb_uv=0\nfreed_mb_venv=0\nfreed_mb_worktree=0\ncandidates_uv=0\nverdict_uv=deferred\nverdict_venv=ok\nverdict_worktree=ok\ndetail=pi-cache-reap.sh exited 7\n' "$(( $(date +%s) - 259200 ))" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"DISK REAPER DEFERRED"*) bad "status: a THREE-DAY-OLD deferral still reads as a benign pause — $OUT" ;;
  *"DISK REAPER NOT HEALTHY"*) ok "status: a stale deferral falls back to ⛔ (the timer may not be firing)" ;;
  *) bad "status: a stale deferral is surfaced neither way — $OUT" ;;
esac
# (4) a STALE record (a timer that stopped firing) is not reported as healthy
printf 'epoch=%s\niso=2026-10-17T00:00:00Z\nmode=apply\nok=1\nrc=0\nclasses=uv\nfreed_mb=5\nfreed_mb_uv=5\nfreed_mb_venv=0\nfreed_mb_worktree=0\nverdict_uv=ok\ndetail=ok\n' "$(( $(date +%s) - 86400 ))" \
  >"$DR/home/.pi/agent/state/disk-reaper.status"
OUT="$(dr_sup)"
case "$OUT" in
  *"DISK REAPER NOT HEALTHY"*"stale"*) ok "status: a stale pass record (timers stopped) is a ⛔, not health" ;;
  *) bad "status: a day-old record still reads healthy — $OUT" ;;
esac

trap 'tb_watchdogs_reap; tb_bound_cleanup; ai1711_cleanup; [ -n "${AI1761_PIDS:-}" ] && kill -9 $AI1761_PIDS 2>/dev/null; rm -rf "$T"' EXIT

# ── 20) `stop` must STOP the doctor loop, not merely its tmux session (#1989 review round 3) ────
# tmux HUPs the pane's `sh -c` wrapper; the loop is the far side of a `bash … | tee` pipeline and can
# survive as an orphan, whose trap never fires. It would then keep LANDING PRs and pruning caches
# after an explicit stop, and a later `start` would leave it invisible to `status`.
say_case "stop ends an ORPHANED doctor loop (a session kill is not proof it is gone)"
SP="$T/stop"; mkdir -p "$SP/bin" "$SP/home" "$SP/o/state/roles" "$SP/tm"
ai_init_repo "$SP/repo"
cat > "$SP/bin/tmux" <<'SH'
#!/bin/bash
# A session that reports itself present and KILLS NOTHING — the measured orphan shape. ⛔ Only for the
# DOCTOR session: the controller's own ownership rules (#1856) must not be exercised by accident here,
# or this arm fails for a reason it is not about.
sub="${1:-}"; shift 2>/dev/null || true
t=""; while [ $# -gt 0 ]; do case "$1" in -t) t="$2"; shift 2 ;; *) shift ;; esac; done
case "$sub" in
  has-session) [ "${t#=}" = "${DOCTOR_SESSION:-cell-doctor}" ] && exit 0; exit 1 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$SP/bin/tmux"
# A loop that IGNORES TERM (so only the KILL backstop can end it), plus its identity record.
bash -c 'trap "" TERM; while :; do sleep 1; done' & FAKE_LOOP=$!
sleep 0.3
ident="$(sed 's/.*) //' "/proc/$FAKE_LOOP/stat" 2>/dev/null | awk '{print $20}')"
case "$ident" in ''|*[!0-9]*) ident="$(ps -p "$FAKE_LOOP" -o lstart= 2>/dev/null)" ;; *) ident="proc:$ident" ;; esac
printf '%s\n' "$FAKE_LOOP" > "$SP/o/state/roles/loop.pid"
printf '%s|%s\n' "$FAKE_LOOP" "$ident" > "$SP/o/state/roles/loop.ident"
: > "$SP/o/state/roles/.desired"
( PATH="$SP/bin:$PATH" HOME="$SP/home" CELL_HOME="$SP/home" REPO="$SP/repo" O="$SP/o" \
    bash "$SUP" stop > "$SP/stop.out" 2>&1 ); SRC=$?
kill -0 "$FAKE_LOOP" 2>/dev/null && still=1 || still=0
kill -KILL "$FAKE_LOOP" 2>/dev/null || true
[ "$still" = 0 ] && ok "stop: the orphaned loop (a TERM-ignoring pid) is actually GONE after stop" \
  || bad "stop: the loop survived stop (pid $FAKE_LOOP) — $(cat "$SP/stop.out")"
[ "$SRC" -eq 0 ] && ok "stop: rc=0 once the loop is gone" || bad "stop: rc=$SRC — $(cat "$SP/stop.out")"
[ ! -f "$SP/o/state/roles/.desired" ] && ok "stop: the desired-state marker is removed (the stop sticks)" \
  || bad "stop: .desired survived"
[ ! -f "$SP/o/state/roles/loop.pid" ] && ok "stop: the loop record is cleared" || bad "stop: loop.pid survived"

# The SESSION may already be gone (a tmux server restart) while the loop survives: the backstop must
# run even then — that is exactly the shape a session-only stop missed.
cat > "$SP/bin/tmux" <<'SH'
#!/bin/bash
exit 1   # no session at all: `has-session` fails for every target
SH
chmod +x "$SP/bin/tmux"
bash -c 'trap "" TERM; while :; do sleep 1; done' & ORPHAN=$!
sleep 0.3
oid="$(sed 's/.*) //' "/proc/$ORPHAN/stat" 2>/dev/null | awk '{print $20}')"
case "$oid" in ''|*[!0-9]*) oid="$(ps -p "$ORPHAN" -o lstart= 2>/dev/null)" ;; *) oid="proc:$oid" ;; esac
printf '%s\n' "$ORPHAN" > "$SP/o/state/roles/loop.pid"
printf '%s|%s\n' "$ORPHAN" "$oid" > "$SP/o/state/roles/loop.ident"
( PATH="$SP/bin:$PATH" HOME="$SP/home" CELL_HOME="$SP/home" REPO="$SP/repo" O="$SP/o" \
    bash "$SUP" stop > "$SP/stop2.out" 2>&1 ); ORC=$?
oalive=0; kill -0 "$ORPHAN" 2>/dev/null && oalive=1
kill -KILL "$ORPHAN" 2>/dev/null || true
[ "$oalive" = 0 ] && [ "$ORC" -eq 0 ] \
  && ok "stop: an orphaned loop is ended even when its tmux SESSION is already gone" \
  || bad "stop: no session -> the orphan survived (alive=$oalive rc=$ORC) — $(cat "$SP/stop2.out")"

# The same fenced end is used by the supersede teardown. Drive the SHIPPED functions directly: a
# teardown that rm's the record without ending the process destroys the only handle on an orphan that
# keeps landing PRs, so this asserts the process is ended, and that a recycled pid is left alone.
say_case "end_loop_pid: ends the recorded loop, abstains on a recycled pid"
EL="$SP/endloop"; mkdir -p "$EL"
{ sed -n '/^sup_pid_ident() {/,/^}/p' "$SUP"; sed -n '/^end_loop_pid() {/,/^}/p' "$SUP"; } > "$EL/lib.sh"
bash -c 'trap "" TERM; while :; do sleep 1; done' & ELP=$!
sleep 0.3
elid="$(bash -c ". '$EL/lib.sh'; sup_pid_ident $ELP")"
printf '%s\n' "$ELP" > "$EL/loop.pid"
printf '%s|%s\n' "$ELP" "$elid" > "$EL/loop.ident"
ER=0
( ROLES_DIR="$EL"; . "$EL/lib.sh"; end_loop_pid ) || ER=$?
elalive=0; kill -0 "$ELP" 2>/dev/null && elalive=1
kill -KILL "$ELP" 2>/dev/null || true
[ "$ER" -eq 0 ] && [ "$elalive" = 0 ] \
  && ok "end_loop_pid: ends the recorded loop process (rc=0, gone) — not just its record" \
  || bad "end_loop_pid: the recorded loop survived (alive=$elalive rc=$ER)"
bash -c 'while :; do sleep 1; done' & ELI=$!
sleep 0.3
printf '%s\n' "$ELI" > "$EL/loop.pid"
printf '%s|proc:1\n' "$ELI" > "$EL/loop.ident"
( ROLES_DIR="$EL"; . "$EL/lib.sh"; end_loop_pid ) || ER2=$?
elialive=0; kill -0 "$ELI" 2>/dev/null && elialive=1
kill -KILL "$ELI" 2>/dev/null || true
[ "${ER2:-0}" -eq 0 ] && [ "$elialive" = 1 ] \
  && ok "end_loop_pid: a recycled pid is NOT signalled (the fence abstains)" \
  || bad "end_loop_pid: signalled a recycled pid (alive=$elialive rc=${ER2:-0})"

# A RECYCLED pid must not be signalled: the recorded identity no longer matches, so stop abstains.
bash -c 'while :; do sleep 1; done' & INNOCENT=$!
sleep 0.3
printf '%s\n' "$INNOCENT" > "$SP/o/state/roles/loop.pid"
printf '%s|proc:1\n' "$INNOCENT" > "$SP/o/state/roles/loop.ident"
( PATH="$SP/bin:$PATH" HOME="$SP/home" CELL_HOME="$SP/home" REPO="$SP/repo" O="$SP/o" \
    bash "$SUP" stop > "$SP/stop3.out" 2>&1 ); RRC=$?
alive=0; kill -0 "$INNOCENT" 2>/dev/null && alive=1
kill -KILL "$INNOCENT" 2>/dev/null || true
# ⛔ The "survived" verdict must be FENCED too: an abstained kill is a SUCCESSFUL stop, so warning
# (and rc=1) here would tell the operator that a stop which worked had failed.
[ "$RRC" -eq 0 ] && ! grep -q 'survived the stop' "$SP/stop3.out" \
  && ok "stop: a recycled pid is not reported as 'survived' (an abstained kill is not a failure)" \
  || bad "stop: a recycled pid made stop fail (rc=$RRC) — $(cat "$SP/stop3.out")"
[ "$alive" = 1 ] && ok "stop: an innocent process with a recycled pid is NOT signalled (identity fence)" \
  || bad "stop: killed a process the loop record did not describe"


# ── 21) PIN-DIR CONFORMANCE and the worker PROVIDER KEY (agent-infra#1852) ────────────────────────
# ⛔ Numbered 21, not 12: §12 is the #1901 queue-target block that landed on main while this change
# was open. Two sections sharing a number is how a reader chasing "§12 says…" lands in the wrong arm.
# Two measured false PASSes of the same shape: a green verdict over a cell that cannot work.
#
# (i) PIN DIR. Three cells had been seeded by a revision that named pin directories with an
# 8-character short sha. The guard required EXACTLY 12, so ONE such directory made `apply` AND `start`
# both refuse ("Remove it by hand if you are sure it holds nothing") while `check` printed every ok
# line and "CELL CAN RUN A CONTROLLER" — zero capacity behind a green verdict. `pin_name_ok` now
# accepts any unambiguous git abbreviation (7..40 hex chars) and `check` asks the conformance question
# itself, so it can no longer certify a cell its own sibling verbs refuse.
#
# (ii) PROVIDER KEY is pinned by §7's extended update-environment model (DEEPSEEK_API_KEY).
#
# The fixture below is self-contained so the arms do not depend on the accumulated state of §9's
# `$P` (whose pin root already holds other revisions' entries).
say_case "pin-dir conformance: check refuses a non-pin entry and accepts an 8-hex pin (#1852)"
Q="$T/pincheck"; mkdir -p "$Q/home/.pi/agent/scripts/lib" "$Q/o" "$Q/bin" "$Q/pin"
seed_provider_store "$Q/home"
ai_init_repo "$Q/repo"
ai_worktree "$Q/harness"
QH="$Q/harness/scripts/orchestrator-harness"
# Mirror the shipped required-worker set in $O — a fixture missing one dies in cmd_check before the
# pin question is reached, which would make the PASS arm prove the wrong thing.
# ⛔ THE SET IS READ FROM THE SHIPPED SCRIPT, never re-typed here. A hand-copied list drifts the
# moment main adds a worker, and it happened on this very merge: `repo-slug.sh` (#2040 review) and
# `cloud-cell-doctor.sh` (#1761) were added while this change was open, so a re-typed list left the
# fixture dying on "worker scripts missing from $O" BEFORE the pin question was reached — the PASS
# arm then proved the wrong refusal while still printing ✅. The extraction is ASSERTED non-empty, so
# a reworded loop in $SUP reddens here instead of silently seeding nothing.
# ⛔ awk, not `sed … | head -1`: an early exit down a pipe lets the producer take SIGPIPE and this
# file runs under `set -o pipefail`, so a MATCH would then read as no match (measured in this file
# already, and the reason `linked_worktree_of` materializes its listing).
QW="$(awk '/^ *for w in .*; do$/{ sub(/^ *for w in /, ""); sub(/; do$/, ""); print; exit }' "$SUP")"
if [ -n "$QW" ]; then
  ok "the required-worker set was read from $SUP ($(printf '%s' "$QW" | wc -w | tr -d ' ') names) — a new worker cannot be missed here"
else
  bad "could not read the required-worker loop from $SUP — the fixture would seed nothing and the pin arms would prove the wrong refusal"
fi
for f in $QW; do
  : > "$Q/o/$f"
done
printf '#!/bin/bash\nexit 0\n' > "$Q/bin/gh"; chmod +x "$Q/bin/gh"
# `check` only READS tmux: has-session false (no controller), everything else a no-op.
cat > "$Q/bin/tmux" <<'SH'
#!/bin/bash
case "${1:-}" in has-session) exit 1 ;; *) exit 0 ;; esac
SH
chmod +x "$Q/bin/tmux"
# The record step ($CELL_HOME) and its declared sibling must BOTH be present, or cmd_check refuses
# on the recorder before it reaches the pin arm (#1717).
stub_recorder_libs "$Q/home/.pi/agent/scripts"   # #4105: every DECLARED sibling (also creates .../scripts/)
printf '#!/bin/bash\nexit 0\n' > "$Q/home/.pi/agent/scripts/record-review.sh"
chmod +x "$Q/home/.pi/agent/scripts/record-review.sh"
stub_rail "$Q"; stub_rail "$Q/home/.pi/agent/scripts"   # #2176: rail source + the cell's provisioned copy
printf '#!/bin/bash\nexit 0\n' > "$Q/record-review.sh"; chmod +x "$Q/record-review.sh"
stub_recorder_libs "$Q"
# GAPS ONLY (see stub_missing): git/python3 stay REAL — the provenance gate reads their output.
stub_missing "$Q/bin" pi
# The harness worktree comes STRAIGHT from `ai_worktree` (clean, at origin/main), so pin HARNESS_REF
# to its own commit: a fixture that edited the tree without committing would redden as DIRTY, not as
# the pin state under test.
QREF="$(git -C "$Q/harness" rev-parse HEAD)"
QQ_OUT=''; QQ_RC=0
qcheck() { qcheck_pin "$Q/pin"; }
qcheck_pin() { # $1 = HARNESS_PIN_DIR
  QQ_OUT="$(PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" ENV_FILE="$Q/keys.env" SESSION="ai1852-$$" \
            O="$Q/o" REPO="$Q/repo" HARNESS="$QH" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$QREF" \
            HARNESS_PIN_DIR="$1" HARNESS_PIN_FILE="$Q/home/.harness-path" \
            MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
            bash "$SUP" check 2>&1)"
  QQ_RC=$?
}

# (i-a) `pin_name_ok` BOUNDARIES, called on the SHIPPED function — not a re-implementation. Sourcing
# with the `status` verb runs the dispatcher harmlessly (nothing is started or written; the tmux stub
# only answers has-session) and defines every function. ENV_FILE points at a nonexistent path, so no
# operator file is sourced. ⛔ Mutation caught: narrowing pin_name_ok back to exactly 12 reddens the
# 8-hex accept arm; deleting the function reddens the existence check below.
pinunit() { # $1 = candidate name; exits 99 if the shipped predicate is absent
  local n="$1"
  (
    set -- status
    # ⛔ `$Q/bin` on PATH: sourcing runs `cmd_status`, which probes tmux. Without the stub it reaches
    # the OPERATOR's default tmux server (this section's comment claims the stub answers; make that true).
    export PATH="$Q/bin:$PATH" CELL_HOME="$Q/pinunit/home" ENV_FILE="$Q/pinunit/none.env" O="$Q/pinunit/o" \
           REPO="$Q/pinunit/repo" HARNESS_PIN_DIR="$Q/pinunit/pin" HARNESS_PIN_FILE="$Q/pinunit/hp"
    . "$SUP" >/dev/null 2>&1
    type -t pin_name_ok >/dev/null 2>&1 || exit 99
    pin_name_ok "$n"
  )
}
pinunit 8ffc2bc3; PU_RC=$?
[ "$PU_RC" != 99 ] && ok "pin_name_ok is defined by the shipped script (the unit arm can run)" \
                   || bad "pin_name_ok is NOT defined by $SUP — the unit arm cannot test it"
if [ "$PU_RC" != 99 ]; then
  for n in 8ffc2bc3 1ef8abb5d181 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; do
    pinunit "$n" && ok "pin_name_ok ACCEPTS '$n' (a valid 7..40-hex git abbreviation)" \
                 || bad "pin_name_ok refused '$n' — an 8-hex pin is the exact case that bricked three cells"
  done
  for n in 8ffc2b aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa notes aa_bbbb aa-bbbb ''; do
    pinunit "$n" && bad "pin_name_ok ACCEPTED '$n' — an operator's non-pin entry would be blessed" \
                 || ok "pin_name_ok REFUSES '$n'"
  done
  # An all-digit name IS hex (so the SPELLING test accepts it) and is NOT a commit (so the DELETE
  # authority, `pin_entry_owned`, refuses it). Pinning the accept HERE keeps the two questions from
  # being conflated — and a mutation that narrows `pin_name_ok` to reject digits would re-brick a cell
  # whose pin abbreviation happened to be all-digit, which this arm catches.
  for n in 20260116 1718000000; do
    pinunit "$n" && ok "pin_name_ok ACCEPTS '$n' (hex — the DELETE side, not this test, refuses it)" \
                 || bad "pin_name_ok refused '$n' — the spelling test must not be the delete authority"
  done
else
  bad "pin_name_ok boundary arms SKIPPED — the predicate is absent"
fi

# (i-b) `check` must REFUSE a pin root holding a non-conforming entry. Before the fix, `check` asked
# every OTHER question while `apply`/`start` died on this one — the false pass. ⛔ Mutation caught:
# removing the cmd_check_pin_dir call reddens this arm (check would certify a cell whose apply/start
# both refuse).
mkdir -p "$Q/pin/notes"
qcheck
[ "$QQ_RC" -ne 0 ] && ok "check REFUSES a pin root holding 'notes' (the non-conforming entry)" \
                   || bad "check CERTIFIED a cell whose apply/start refuse — the false pass is back: $QQ_OUT"
case "$QQ_OUT" in
  *"holds 'notes'"*) ok "check: names the offending entry ('notes'), not just 'pin'" ;;
  *) bad "check: the refusal does not name the offending entry — $QQ_OUT" ;;
esac
case "$QQ_OUT" in
  *"'apply' AND 'start' both refuse"*) ok "check: says apply/start also refuse here (the shared verdict)" ;;
  *) bad "check: the refusal does not mention apply/start refusing too — $QQ_OUT" ;;
esac
case "$QQ_OUT" in
  *"CELL CAN RUN"*) bad "check: printed the CELL CAN RUN banner despite the non-pin entry" ;;
  *) ok "check: no CELL CAN RUN banner on the non-conforming pin root" ;;
esac

# (i-c) THE POSITIVE ARM — the exact measured case. An 8-hex pin directory must NOT refuse, and check
# must reach the banner. With the old exactly-12 guard this either refused (once check asked) or was
# never asked (the bug); both directions are pinned by (i-b)+(i-c).
rm -rf "$Q/pin/notes"
mkdir -p "$Q/pin/8ffc2bc3"
qcheck
[ "$QQ_RC" -eq 0 ] && ok "check PASSES with an 8-hex pin dir in the root (the measured bricking case)" \
                   || bad "check FALSE-BLOCKED an 8-hex pin dir — the fix regressed: $QQ_OUT"
case "$QQ_OUT" in
  *"CELL CAN RUN A CONTROLLER"*) ok "check: reaches the CELL CAN RUN banner with an 8-hex pin" ;;
  *) bad "check: no CELL CAN RUN banner with an 8-hex pin — $QQ_OUT" ;;
esac

# (i-d) ⛔ THE DELETE AUTHORITY IS A CONTENT TEST, NOT A SPELLING ONE (agent-infra#1852, the defect the
# owner introduced by widening the name pattern). `20260116` (a date) and `1718000000` (an epoch) are
# valid hex, so `pin_name_ok` accepts them and `assert_pin_dir_safe` blessed the root — and `cmd_prune`,
# run UNATTENDED from `cmd_start`, `rm -rf`'d every non-active subdirectory. `pin_entry_owned` requires
# the name to resolve to a commit in $HARNESS_REPO. ⛔ Mutation caught: reverting the content test to
# the name test reddens the two ALL-DIGIT arms (the operator's date-named dir would be reclaimed).
say_case "prune reclaims a real superseded pin but NEVER an all-digit name that is not a commit (#1852)"
PD="$T/pindel"; PD_LIVE="$(pinsha "$AI" 8)"; PD_DEAD="$(pinsha "$AI" 12)"
mkdir -p "$PD/home" "$PD/pin"
for n in "$PD_LIVE" "$PD_DEAD" 20260116 1718000000; do
  mkdir -p "$PD/pin/$n/scripts/orchestrator-harness"
  printf 'x\n' > "$PD/pin/$n/marker"
done
printf '%s\n' "$PD/pin/$PD_LIVE/scripts/orchestrator-harness" > "$PD/home/.harness-path"
PD_OUT="$(CELL_HOME="$PD/home" ENV_FILE="$PD/keys.env" SESSION="ai1852-pd-$$" O="$PD/o" REPO="$PD/repo" \
          HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS="$PD/pin/$PD_LIVE/scripts/orchestrator-harness" \
          HARNESS_PIN_DIR="$PD/pin" HARNESS_PIN_FILE="$PD/home/.harness-path" bash "$SUP" prune --caches 2>&1)"
[ -d "$PD/pin/$PD_LIVE" ] && ok "prune kept the ACTIVE pin" || bad "prune deleted the ACTIVE pin — $PD_OUT"
[ ! -e "$PD/pin/$PD_DEAD" ] && ok "prune RECLAIMED a superseded pin whose name resolves to a real commit (the reclaim arm is non-vacuous)" \
                            || bad "prune kept a genuinely superseded real-commit pin — the content test over-refuses"
[ -d "$PD/pin/20260116" ] && ok "prune did NOT reclaim '20260116' — hex-shaped but not a commit (the ALL-DIGIT delete is closed)" \
                          || bad "prune rm -rf'd an operator's date-named directory — the SPELLING test is still the delete authority"
[ -d "$PD/pin/1718000000" ] && ok "prune did NOT reclaim '1718000000' — an epoch is not a commit either" \
                           || bad "prune rm -rf'd an all-digit epoch-named directory"

# (i-e) ⛔ CANNOT-VERIFY IS NOT A PASS (check side). `ls -A`'s failure was swallowed by `2>/dev/null`,
# so an unreadable pin root read as EMPTY (safe) and `check` certified the cell. ⛔ Mutation caught:
# restoring the swallow makes this arm certify an unreadable root. `chmod 000` denies READDIR (so the
# read fails) while `-d`/`-e` still answer, which is the exact shape.
say_case "check REFUSES an UNREADABLE pin root instead of reading it as empty (#1852)"
# ⛔ The premise is `chmod` denying READDIR, which is a NON-ROOT property (root's CAP_DAC_* bypass
# it), so as root these arms would false-RED a product bug that does not exist. Skip loudly there;
# CI and the normal cell are non-root, which is where they run.
if [ "$(id -u)" -eq 0 ]; then
  echo "  ⏭ SKIP: running as root — chmod does not deny READDIR, so the EACCES premise is unavailable"
else
  chmod 000 "$Q/pin"
  qcheck
  [ "$QQ_RC" -ne 0 ] && ok "check REFUSED an unreadable pin root (EACCES is not 'empty')" \
                     || bad "check CERTIFIED an unreadable pin root — cannot-verify read as empty: $QQ_OUT"
  case "$QQ_OUT" in
    *"cannot be READ"*) ok "check names the cannot-verify state (a READ failure), not a missing pin" ;;
    *) bad "check's refusal does not name the unreadable state — $QQ_OUT" ;;
  esac
  chmod 755 "$Q/pin"
fi
qcheck
[ "$QQ_RC" -eq 0 ] && ok "check passes again once the pin root is readable (the refusal is not sticky)" \
                   || bad "check still refuses a readable pin root (rc=$QQ_RC) — $QQ_OUT"

# (i-f) ⛔ The SAME cannot-verify shape on the DELETE side. The failure is surfaced as 2 instead of
# being read as "empty", so prune REFUSES. ⛔ Mutation caught: restoring `2>/dev/null` makes prune
# exit 0 (the two refusal arms redden). Note the deletion arm below holds in BOTH states — a failed
# `ls` and a failed glob report the same nothing — so it is a safety assertion, not the discriminator;
# the discriminator is the refusal. (The swallowing is genuinely destructive when `ls` itself is
# absent or errors: the glob then still expands and the sweep proceeds with no read at all.)
say_case "prune REFUSES an unreadable pin root — the delete side never reclaims blind (#1852)"
if [ "$(id -u)" -eq 0 ]; then
  echo "  ⏭ SKIP: running as root — chmod does not deny READDIR, so the delete-side EACCES premise is unavailable"
else
  IU="$T/unreadprune"; IUN="$(pinsha "$AI" 12)"
  mkdir -p "$IU/home" "$IU/pin/$IUN/scripts/orchestrator-harness"
  printf 'x\n' > "$IU/pin/$IUN/marker"
  printf '%s\n' "$IU/otherpin/scripts/orchestrator-harness" > "$IU/home/.harness-path"
  chmod 300 "$IU/pin"
  IU_OUT="$(CELL_HOME="$IU/home" ENV_FILE="$IU/keys.env" SESSION="ai1852-iu-$$" O="$IU/o" REPO="$IU/repo" \
            HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS="$IU/not-a-repo" \
            HARNESS_PIN_DIR="$IU/pin" HARNESS_PIN_FILE="$IU/home/.harness-path" bash "$SUP" prune --caches 2>&1)"; IU_RC=$?
  [ "$IU_RC" -ne 0 ] && ok "prune REFUSED an unreadable pin root (delete side fails closed)" \
                     || bad "prune accepted an unreadable pin root — $IU_OUT"
  case "$IU_OUT" in
    *"cannot be READ"*) ok "prune names the cannot-verify state on the delete side" ;;
    *) bad "prune's refusal does not name the unreadable state — $IU_OUT" ;;
  esac
  chmod 755 "$IU/pin"
  [ -d "$IU/pin/$IUN" ] && ok "nothing was deleted from a root prune could not read (the refusal preceded every rm -rf)" \
                        || bad "prune DELETED from a root it could not read — SILENT DESTRUCTION"
fi

# (i-g) `cmd_check_pin_dir` asked a WEAKER question than `assert_pin_dir_safe` in two more branches:
# (1) no containment deny-list, so `HARNESS_PIN_DIR=$CELL_HOME` holding only hex dirs was certified by
# `check` while apply/start/prune died "it CONTAINS … which this cell needs"; (2) a `"$dir"/*` glob
# skipped HIDDEN entries, so a root whose only entry was a hidden DIRECTORY read as empty-and-safe on
# the check side while the delete side refused the same root. The shared predicate answers both.
# ⛔ Mutation caught: either branch reverts to a false pass and reddens its arm.
# ⛔ The hidden entry here is a DIRECTORY named `.hidden-pin`, not `.DS_Store`: an OS droppings FILE is
# deliberately TOLERATED (review round 3 measured a cell bricked by one Finder visit), so pinning the
# false pass on `.DS_Store` would pin the wrong rule. The arm right below pins the tolerance in the
# other direction, so neither can be changed without a red.
say_case "check refuses a pin root that CONTAINS the cell home, or whose only entries are hidden (#1852)"
qcheck_pin "$Q/home"
[ "$QQ_RC" -ne 0 ] && ok "check REFUSES a HARNESS_PIN_DIR that CONTAINS the cell home" \
                   || bad "check CERTIFIED a pin root over the cell home — apply/start/prune die here: $QQ_OUT"
case "$QQ_OUT" in
  *"CONTAINS"*) ok "check names the containment (same reason apply/start give)" ;;
  *) bad "check's containment refusal does not say CONTAINS — $QQ_OUT" ;;
esac
# ⛔ THE REMEDY MUST MATCH THE CAUSE. The merged footer told the operator to "Remove it by hand if you
# are sure it holds nothing" for a root that CONTAINS the cell home — i.e. it prescribed deleting
# keys.env and the orchestrator state, the exact action the denial exists to prevent (review round 5,
# measured against the shipped script). Pinned on BOTH callers: check (here) and the delete side below.
case "$QQ_OUT" in
  *"dedicated worktree path"*) ok "check's containment refusal prescribes the right remedy" ;;
  *) bad "check's containment refusal does not say to use a dedicated pin root — $QQ_OUT" ;;
esac
case "$QQ_OUT" in
  *"Remove it by hand"*) bad "check's containment refusal tells the operator to DELETE the cell home — $QQ_OUT" ;;
  *) ok "check's containment refusal never advises deleting the cell home" ;;
esac
SA_OUT="$(PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" ENV_FILE="$Q/keys.env" SESSION="ai1852-sa-$$" \
          O="$Q/o" REPO="$Q/repo" HARNESS="$QH" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$QREF" \
          HARNESS_PIN_DIR="$Q/home" HARNESS_PIN_FILE="$Q/home/.harness-path" bash "$SUP" apply 2>&1)"; SA_RC=$?
[ "$SA_RC" -ne 0 ] && ok "apply REFUSES a pin root over the cell home (delete side)" \
                   || bad "apply accepted HARNESS_PIN_DIR=\$CELL_HOME — it would rm -rf the cell home: $SA_OUT"
case "$SA_OUT" in
  *"dedicated worktree path"*) ok "the delete-side refusal prescribes the right remedy" ;;
  *) bad "the delete-side refusal does not say to use a dedicated pin root — $SA_OUT" ;;
esac
case "$SA_OUT" in
  *"Remove it by hand"*) bad "the delete-side refusal tells the operator to DELETE the cell home — $SA_OUT" ;;
  *) ok "the delete-side refusal never advises deleting the cell home" ;;
esac
HC="$T/pinhidden"; mkdir -p "$HC/.hidden-pin"
qcheck_pin "$HC"
[ "$QQ_RC" -ne 0 ] && ok "check REFUSES a root whose ONLY entry is a hidden DIRECTORY (a glob would skip it)" \
                   || bad "check CERTIFIED a hidden-only root — the glob skipped it: $QQ_OUT"
case "$QQ_OUT" in
  *".hidden-pin"*) ok "check names the hidden entry rather than reading the root as empty" ;;
  *) bad "check does not name the hidden entry — $QQ_OUT" ;;
esac
# ⛔ THE OTHER DIRECTION: an OS droppings FILE must NOT brick the cell. A single Finder visit to the pin
# root (the default is `$CELL_HOME/harness` on the operators' macOS server) creates `.DS_Store`, and
# refusing it took all FOUR verbs down until a human deleted the file — measured in review round 3.
# The file is a regular, non-symlink entry with a known name, so nothing of ours can hide behind it.
HD="$T/pindroppings"; mkdir -p "$HD"; printf 'x\n' > "$HD/.DS_Store"
qcheck_pin "$HD"
[ "$QQ_RC" -eq 0 ] && ok "check TOLERATES a root whose only entry is an OS droppings file ('.DS_Store')" \
                  || bad "check REFUSED a root holding only '.DS_Store' — one Finder visit bricks the cell: $QQ_OUT"
# A dangling symlink is NOT droppings: `-L` true and `-d` false is the property `ls -A` exists for.
HL="$T/pindangling"; mkdir -p "$HL"; ln -s "$HL/does-not-exist" "$HL/dead-link"
qcheck_pin "$HL"
[ "$QQ_RC" -ne 0 ] && ok "check still REFUSES a dangling symlink in the pin root (droppings tolerance is file-only)" \
                   || bad "check certified a root holding a dangling symlink — $QQ_OUT"

# (i-g2) ⛔ A SIBLING COMPONENT OF OURS WRITES INTO THE PIN ROOT (#2812). `harness-apply` records the
# commit it converged this box to INSIDE `HARNESS_PIN_DIR` (`.agent-infra-version`), so `apply` refused
# on the delete side for ever AND the entry returned on every 10-minute tick — which makes the guard's
# own remedy ("remove it by hand") unavailable, because the file is ours. Measured on pi-cell-3,
# 2026-10-25: the orchestrator was `active` for days, then never came back once the applier was enabled.
# ⛔ THE POLARITY IS THE CONTRACT, so all three arms below are required: the harness's own NAMED records
# are tolerated, an UNKNOWN entry is still refused (a fix that tolerates any file would let `apply`
# silently destroy someone's data — worse than the defect), and a SYMLINK of an allowed NAME does not
# qualify (the `[ ! -L ]` condition). ⛔ Mutation caught: deleting the new case arm reddens (a).
say_case "harness metadata in the pin root is TOLERATED, an unknown entry still REFUSED (#2812)"
HM="$T/pinharnessmeta"; mkdir -p "$HM/pin/a1b2c3d4e5f6"
printf 'a1b2c3d4e5f6\n' > "$HM/pin/.agent-infra-version"
qcheck_pin "$HM/pin"
[ "$QQ_RC" -eq 0 ] && ok "(a) check ACCEPTS a pin root holding 'a1b2c3d4e5f6/' plus '.agent-infra-version'" \
                   || bad "(a) check REFUSED a pin root whose only extra entry is the harness's own version record — enabling the applier makes the cell permanently unstartable: $QQ_OUT"
# The DELETE side is the one that actually bricked the cell, so it is asked too (`apply` on this root
# must not reach the "not a pin directory" refusal). Any other outcome is allowed: this arm pins the
# CONFORMANCE answer, not apply's re-pin work.
HA_OUT="$(PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" ENV_FILE="$Q/keys.env" SESSION="ai1852-ha-$$" \
          O="$Q/o" REPO="$Q/repo" HARNESS="$QH" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$QREF" \
          HARNESS_PIN_DIR="$HM/pin" HARNESS_PIN_FILE="$Q/home/.harness-path" bash "$SUP" apply 2>&1)"
case "$HA_OUT" in
  *"not a pin directory"*) bad "(a) apply's delete-side guard STILL refuses the harness's own version record — the shipped applier bricks the controller: $HA_OUT" ;;
  *) ok "(a) apply does not refuse the pin root over the harness's own version record (delete side agrees with check)" ;;
esac
# (b) AN UNKNOWN ENTRY IS STILL REFUSED. This is the arm that keeps the tolerance from becoming "any
# file is fine": the guard exists because `apply` deletes and re-materialises the root.
HU="$T/pinunknown"; mkdir -p "$HU/pin/a1b2c3d4e5f6"
printf 'a1b2c3d4e5f6\n' > "$HU/pin/.agent-infra-version"
printf 'not ours\n' > "$HU/pin/someone-elses-notebook.txt"
qcheck_pin "$HU/pin"
[ "$QQ_RC" -ne 0 ] && ok "(b) check still REFUSES an UNKNOWN entry beside the same pin dir and the version record" \
                   || bad "(b) check CERTIFIED a root holding an unknown file — the tolerance degenerated into \"any entry is fine\": $QQ_OUT"
case "$QQ_OUT" in
  *"someone-elses-notebook.txt"*) ok "(b) the refusal NAMES the unknown entry" ;;
  *) bad "(b) the refusal does not name the unknown entry — $QQ_OUT" ;;
esac
# (c) A SYMLINK IS NOT A RECORD. `harness-apply` writes a regular file; a link named like it is an
# UNKNOWN indirection in a directory `apply` is about to `rm -rf`, so it stays refused.
HS="$T/pinmetasymlink"; mkdir -p "$HS/pin/a1b2c3d4e5f6"
printf 'elsewhere\n' > "$HS/target"
ln -s "$HS/target" "$HS/pin/.agent-infra-version"
qcheck_pin "$HS/pin"
[ "$QQ_RC" -ne 0 ] && ok "(c) check still REFUSES a SYMLINK named '.agent-infra-version'" \
                   || bad "(c) check certified a root whose version record is a symlink — the [ ! -L ] condition was dropped: $QQ_OUT"
case "$QQ_OUT" in
  *".agent-infra-version"*) ok "(c) the refusal names the symlinked entry" ;;
  *) bad "(c) the refusal does not name the symlinked entry — $QQ_OUT" ;;
esac

# (i-h) ⛔ THE CONTENT TEST IS THE DELETE SIDE'S ALONE. If the shared CONFORMANCE predicate consulted it,
# an unresolved `$HARNESS_REPO` would make `check` refuse a legitimate pin root — a false block. So the
# predicate does NOT consult it (0 = conforms), while the delete authority fails CLOSED (2 = cannot
# verify). Directions pinned by unit arms on the shipped functions plus an end-to-end prune.
say_case "an unresolved HARNESS_REPO fails the DELETE authority closed without false-blocking check (#1852)"
pp_run() { # $1 = HARNESS_REPO value, $2 = function, $3.. = args
  local repo="$1" fn="$2"; shift 2
  local -a pargs=("$@")          # ⛔ capture BEFORE `set -- status`: sourcing resets $@
  (
    set -- status
    # ⛔ `$Q/bin` on PATH for the same reason as `pinunit`: the source runs `cmd_status`, whose tmux
    # probes must hit the stub, never the operator's default server.
    export PATH="$Q/bin:$PATH" CELL_HOME="$T/pp/home" ENV_FILE="$T/pp/none.env" O="$T/pp/o" REPO="$T/pp/repo" \
           HARNESS_PIN_DIR="$Q/pin" HARNESS_PIN_FILE="$T/pp/hp" HARNESS_REPO="$repo"
    . "$SUP" >/dev/null 2>&1
    type -t "$fn" >/dev/null 2>&1 || exit 99
    "$fn" "${pargs[@]}"
  )
}
pp_run "$AI" pin_root_conformance "$Q/pin"; PPRC=$?
[ "$PPRC" = 0 ] && ok "conformance does NOT consult the delete authority — '$Q/pin' holds '8ffc2bc3', no commit in \$AI, yet it still conforms" \
                || bad "pin_root_conformance refused a legitimate pin root because it consulted the content test (rc=$PPRC)"
# The EMPTY-HARNESS_REPO guard. The script self-derives HARNESS_REPO from its own checkout at load,
# so an empty ENV var is not enough to reach the branch — clear it after the source, which is the
# state a box with no checkout anywhere reaches.
(
  set -- status
  export PATH="$Q/bin:$PATH" CELL_HOME="$T/pp/home" ENV_FILE="$T/pp/none.env" O="$T/pp/o" REPO="$T/pp/repo" \
         HARNESS_PIN_DIR="$Q/pin" HARNESS_PIN_FILE="$T/pp/hp" HARNESS_REPO="$AI"
  . "$SUP" >/dev/null 2>&1
  HARNESS_REPO=""
  pin_entry_owned "$(pinsha "$AI" 12)"
); PPRC=$?
[ "$PPRC" = 2 ] && ok "the delete authority returns CANNOT VERIFY for an EMPTY \$HARNESS_REPO (prune must not reclaim blind)" \
                || bad "pin_entry_owned did not fail closed on an empty HARNESS_REPO (rc=$PPRC)"
pp_run "$T/not-a-repo" pin_entry_owned "$(pinsha "$AI" 12)"; PPRC=$?
[ "$PPRC" = 2 ] && ok "the delete authority returns CANNOT VERIFY when HARNESS_REPO is not a git checkout" \
                || bad "pin_entry_owned did not fail closed on a non-repo HARNESS_REPO (rc=$PPRC)"
PG="$T/pinunres"; PGN="$(pinsha "$AI" 12)"; mkdir -p "$PG/home" "$PG/pin/$PGN/scripts/orchestrator-harness"
printf 'x\n' > "$PG/pin/$PGN/marker"
printf '%s\n' "$PG/otherpin/scripts/orchestrator-harness" > "$PG/home/.harness-path"
PG_OUT="$(CELL_HOME="$PG/home" ENV_FILE="$PG/keys.env" SESSION="ai1852-pg-$$" O="$PG/o" REPO="$PG/repo" \
          HARNESS_REPO="$T/not-a-repo" HARNESS_FETCH=0 HARNESS="$PG/not-a-repo" \
          HARNESS_PIN_DIR="$PG/pin" HARNESS_PIN_FILE="$PG/home/.harness-path" bash "$SUP" prune --caches 2>&1)"; PG_RC=$?
[ "$PG_RC" -eq 0 ] && ok "prune does not crash when it cannot verify a pin name" || bad "prune exited $PG_RC on a non-repo HARNESS_REPO — $PG_OUT"
[ -d "$PG/pin/$PGN" ] && ok "prune did NOT reclaim a pin it could not verify (delete side fails closed on a non-repo HARNESS_REPO)" \
                      || bad "prune reclaimed blind against a non-repo HARNESS_REPO — SILENT DESTRUCTION"
# The DIAGNOSIS must match the non-answer: "cannot VERIFY" (2) is not "does not resolve to a commit"
# (1). A single message for both is this file's own "instrument that cannot answer its own question".
case "$PG_OUT" in
  *"cannot VERIFY"*) ok "prune names the cannot-verify cause, not a non-resolution it could not observe" ;;
  *"does not resolve to a commit"*) bad "prune reports a non-resolution when HARNESS_REPO could not be consulted at all — $PG_OUT" ;;
  *) bad "prune's skip message does not name the cannot-verify cause — $PG_OUT" ;;
esac

# (i-i) ⛔ ALL FOUR VERBS ASK THE CONFORMANCE QUESTION — INCLUDING `apply`'s NO-OP PATH. A fresh review
# found `assert_pin_dir_safe` sitting inside `harness_apply`'s re-pin `else`, so `apply` on a cell whose
# harness was ALREADY at the ref printed "unchanged" and exited 0 while `check`/`start`/`prune` all
# refused the same pin root — and `check`'s own message asserts that `apply` refuses. The guard is
# hoisted above the branch. ⛔ Mutation caught: moving it back inside the `else` reddens this arm (the
# fixture harness is clean and at the ref, so the no-op path is taken).
say_case "apply refuses a non-conforming pin root even when the harness is UNCHANGED (#1852)"
mkdir -p "$Q/pin/notes"
QA_OUT="$(PATH="$Q/bin:$PATH" CELL_HOME="$Q/home" ENV_FILE="$Q/keys.env" SESSION="ai1852-qa-$$" \
          O="$Q/o" REPO="$Q/repo" HARNESS="$QH" HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_REF="$QREF" \
          HARNESS_PIN_DIR="$Q/pin" HARNESS_PIN_FILE="$Q/home/.harness-path" bash "$SUP" apply 2>&1)"; QA_RC=$?
[ "$QA_RC" -ne 0 ] && ok "apply REFUSED a non-conforming pin root on its no-op path" \
                   || bad "apply certified a cell check/start/prune refuse — the no-op path skipped the guard: $QA_OUT"
case "$QA_OUT" in
  *"holds 'notes'"*) ok "apply names the offending entry (the shared predicate's reason)" ;;
  *) bad "apply's refusal does not name the entry — $QA_OUT" ;;
esac
rm -rf "$Q/pin/notes"

# (i-j) rc 2 is TWO states, and the callers must not describe one as the other. A root whose `ls -A`
# FAILED has a permission/IO remedy; a root that listed non-empty and whose every entry then VANISHED
# (a concurrent `apply`/`prune`) has "retry in a moment". The reason is carried out in PIN_ROOT_BAD
# the way rc 1's is.
# ⛔ The vanish state is provoked DETERMINISTICALLY with a stub `ls` that names an entry which does not
# exist — no race, no flake. BOTH stubs are on PATH for the SOURCE too ($VQ/bin supplies the fake
# `ls`, $Q/bin the `tmux` stub): sourcing runs `cmd_status`, whose tmux probes must not reach the
# operator's default server. The `ls` stub FORWARDS to the real `ls` until a marker file exists, so
# sourcing sees ordinary listings. ⛔ Mutation caught:
# dropping the PIN_ROOT_BAD assignment on that return makes the message fall back to "cannot be
# READ …" and reddens both arms of this case.
say_case "a vanished-mid-read pin root is NOT reported as 'cannot be READ' (#1852)"
VQ="$T/vanishmid"; mkdir -p "$VQ/pin" "$VQ/bin"
printf '#!/bin/sh\nif [ -f "%s" ]; then echo ghost; else exec /bin/ls "$@"; fi\n' "$VQ/active" > "$VQ/bin/ls"
chmod +x "$VQ/bin/ls"
: > "$VQ/active"
VBAD="$(
  set -- status
  export PATH="$VQ/bin:$Q/bin:$PATH" CELL_HOME="$VQ/cell" ENV_FILE="$VQ/none.env" O="$VQ/o" REPO="$VQ/repo" \
         HARNESS_PIN_DIR="$VQ/pin" HARNESS_PIN_FILE="$VQ/hp"
  . "$SUP" >/dev/null 2>&1
  pin_root_conformance "$VQ/pin"; echo "rc=$?"; echo "bad=$PIN_ROOT_BAD"
)"
case "$VBAD" in *"rc=2"*) ok "the vanish state is rc 2 (cannot verify), not a pass" ;; *) bad "pin_root_conformance did not answer 2 for a vanished entry — $VBAD" ;; esac
case "$VBAD" in *"vanished"*) ok "the reason names the vanish, not a read failure" ;; *) bad "the rc-2 reason does not name the vanish — $VBAD" ;; esac
VQ_OUT="$(
  set -- status
  export PATH="$VQ/bin:$Q/bin:$PATH" CELL_HOME="$VQ/cell" ENV_FILE="$VQ/none.env" O="$VQ/o" REPO="$VQ/repo" \
         HARNESS_PIN_DIR="$VQ/pin" HARNESS_PIN_FILE="$VQ/hp"
  . "$SUP" >/dev/null 2>&1
  cmd_check_pin_dir 2>&1
)"; VQ_RC=$?
rm -f "$VQ/active"
[ "$VQ_RC" -ne 0 ] && ok "check REFUSES a vanished-mid-read root" || bad "check certified a root whose entries vanished mid-read — $VQ_OUT"
case "$VQ_OUT" in
  *"vanished"*) ok "check's message names the vanish" ;;
  *"cannot be READ"*) bad "check blames a READ failure it never observed — the two rc-2 states are conflated: $VQ_OUT" ;;
  *) bad "check's refusal does not name the vanish — $VQ_OUT" ;;
esac

# (i-k) ⛔ The containment deny-list compares PHYSICAL paths. Written as a raw string compare it was
# defeated by SPELLING: `HARNESS_PIN_DIR=$CELL_HOME` was refused while `$CELL_HOME/` — the same
# directory, one trailing slash — CONFORMED, and `$CELL_HOME/../cell` conformed too. That deny-list is
# the only guard between the sweep and `rm -rf` over the cell home, so one operator-typed slash
# disarmed it (review round 3, measured). ⛔ Mutation caught: reverting to `case "$p" in "$dir"…`
# reddens the slash and `..` arms while the bare spelling stays green.
say_case "containment is not defeated by path SPELLING (trailing slash, '..', '//') (#1852)"
NC="$T/pinspell"; mkdir -p "$NC/cell/keep" "$NC/pin/$(pinsha "$AI" 12)"
spell() { # $1 = the HARNESS_PIN_DIR spelling to test, resolved from $NC (so relative spellings work)
  local sd="$1"                  # ⛔ capture BEFORE `set -- status`: sourcing resets $@
  (
    cd "$NC" || exit 3            # relative spellings below are relative to the cell home's PARENT
    set -- status
    export PATH="$Q/bin:$PATH" CELL_HOME="$NC/cell" ENV_FILE="$NC/none.env" O="$NC/o" REPO="$NC/repo" \
           HARNESS_PIN_DIR="$sd" HARNESS_PIN_FILE="$NC/hp"
    . "$SUP" >/dev/null 2>&1
    pin_root_conformance "$sd"; echo "rc=$?"; echo "bad=$PIN_ROOT_BAD"
  )
}
# Every spelling of ONE directory must get the same answer. The last two are the cases a missing tail
# makes reachable: `…/cell/nonexistent/..` names the cell home while `-e` on it is FALSE (the `..`
# cannot be resolved through a missing component), so resolving only the EXISTING part let it conform.
# ⛔ The RELATIVE arms are not decoration: a version of `pin_path_real` that REFUSED relative input
# ("return 1 on a non-absolute path") made the deny-list fail OPEN — the predicate fell back to the
# spelled `cell`, no absolute deny-list entry matched, and a relative root conformed while the same
# directory absolute was refused (VGATE round 4, reproduced). `$NC` is the cell home's parent, so
# `cell`, `./cell`, `cell/` and `../pinspell/cell` all name `$NC/cell`.
for sp in "$NC/cell" "$NC/cell/" "$NC/cell//" "$NC/cell/../cell" "$NC/cell/." \
          "$NC/cell/nonexist/.." "$NC/cell/nonexist/../cell/.." \
          cell ./cell cell/ ../pinspell/cell; do
  SP_OUT="$(spell "$sp")"
  case "$SP_OUT" in
    *"rc=1"*CONTAINS*) ok "refused as CONTAINS the cell home: $sp" ;;
    *) bad "spelling '$sp' was NOT refused as containment — the deny-list is defeated by spelling: $SP_OUT" ;;
  esac
done
SP_OUT="$(spell "$NC/pin")"
case "$SP_OUT" in
  *"rc=0"*) ok "a legitimate pin root still conforms (normalization does not over-refuse)" ;;
  *) bad "normalization broke a legitimate pin root — $SP_OUT" ;;
esac

# (i-l) ⛔ The DELETE authority must separate "that name is not a commit of ours" (rc 1) from "the
# object store could not be READ" (rc 2). Collapsed, an EACCES on a loose object printed the
# affirmative "its name does not resolve to a commit" — an instrument asserting a fact it could not
# observe — and masked a blocked reclaim as "not a pin" (review round 3, reproduced).
say_case "the delete authority separates 'not a pin' from 'cannot read the object store' (#1852)"
pp_run "$AI" pin_entry_owned "aaaaaaaaaaaa"; PPRC=$?
[ "$PPRC" = 1 ] && ok "a name that resolves to nothing is 'provably not ours' (rc 1)" \
                || bad "pin_entry_owned answered $PPRC for a missing name — expected 1"
if [ "$(id -u)" -eq 0 ]; then
  echo "  ⏭ SKIP: running as root — chmod does not deny reading a loose object"
else
  OC="$(git -C "$AI" rev-parse HEAD)"; ONAME="$(pinsha "$AI" 12)"; OBJ="$AI/.git/objects/${OC:0:2}/${OC:2}"
  if [ -f "$OBJ" ]; then
    chmod 000 "$OBJ"
    OR_OUT="$(
      set -- status
      export PATH="$Q/bin:$PATH" CELL_HOME="$T/pp/home" ENV_FILE="$T/pp/none.env" O="$T/pp/o" \
             REPO="$T/pp/repo" HARNESS_PIN_DIR="$Q/pin" HARNESS_PIN_FILE="$T/pp/hp" HARNESS_REPO="$AI"
      . "$SUP" >/dev/null 2>&1
      pin_entry_owned "$ONAME"; echo "rc=$?"; echo "err=$PIN_OWNED_ERR"
    )"
    chmod 644 "$OBJ"
    case "$OR_OUT" in
      *"rc=2"*) ok "an unreadable object store is 'cannot verify' (rc 2), not 'not a pin'" ;;
      *) bad "pin_entry_owned reported a read failure as a clean absence — $OR_OUT" ;;
    esac
    case "$OR_OUT" in
      *"err="*"unable to open"*|*"err="*"Permission denied"*) ok "the diagnostic is carried out so prune can print it" ;;
      *) bad "PIN_OWNED_ERR does not carry git's diagnostic — $OR_OUT" ;;
    esac
  else
    echo "  ⏭ SKIP: the fixture's head object is packed — no loose object to deny"
  fi
fi

# (10) A DERIVED $REPO IS VALIDATED BEFORE IT REACHES THE TMUX COMMAND STRING (#1935 review).
# `cmd_start` runs its metacharacter guard BEFORE `assert_repo` derives the checkout (`start` calls
# `cmd_check`, which is where the derivation happens) — and that guard SKIPS an empty value. So a
# derived path was the one interpolated value that reached `new-session "… REPO='$REPO' …"`
# unvalidated: a checkout directory whose name carries a quote closes the quote and the remainder is
# parsed as shell. The fix mirrors the `$HARNESS` re-check that exists for exactly this class (a value
# that CHANGES after the guard). Driven through the shipped `check`, because that is the path a real
# `start` takes.
say_case "a DERIVED REPO is validated before it reaches the tmux command string (#1935)"
# ⛔ THE ARM MUST BE HERMETIC IN BOTH DIRECTIONS (#1935 review, P2 ×2).
#  1. The fixture repos carry a UNIQUE origin slug and `OR` is DECLARED to match it. With `OR` unset
#     the resolver applies NO origin filter (cloud-cell-supervisor.sh: the comparison lives inside
#     `if [ -n "${OR:-}" ]`), so EVERY provisioning candidate that is a checkout counts — and the
#     candidate list hardcodes `/tmp/cell` and `$CELL_HOME/cell`, precisely where bring-up clones on
#     a real cell. On such a box this control arm refused with "2 candidate checkouts match" and the
#     quote arm reded on its second assertion ("an UNRELATED reason"), so the section proved nothing
#     there and failed there.
#  2. Every path literal is compared against the resolver's `pwd -P` form (it prints the value AFTER
#     `cd … && pwd -P`), so the expected side is canonicalized too — macOS `/var` -> `/private/var`
#     rewrites `$TMPDIR`, and a raw `$T`-spelled expectation then matches nowhere.
#     (Same rule the claim-cwd/refresh-scout suites state.)
# ⛔ $Q IS NOT THE QUEUE FIXTURE AT THIS POINT, AND IT IS NOT ONE ON main EITHER (#1935 review).
# `Q` is re-assigned by LATER sections for their own private fixtures (the pin-check section sets
# `Q="$T/pincheck"`), so aliasing this section through `Q` made it depend on SECTION ORDER: after that
# section landed, `$Q/harness` became a checkout with no root-level worker scripts and `check` died
# "…/orch-loop.sh missing" BEFORE the derived-REPO guard — the quote arm then "passed" for an unrelated
# reason (a false PASS this arm's own second assertion exists to forbid) and the control reded. The
# queue fixture is therefore referenced by ITS OWN path, captured where it is built.
D3Q="$T/queue"
D3="$T/derived"; mkdir -p "$D3/o" "$D3/st" "$D3/we'ird"
ai_init_repo "$D3/we'ird"
# The unique slug is what makes the origin filter bind to EXACTLY these fixtures: no real box has a
# checkout whose origin is acme/widget, so a stray /tmp/cell cannot join the candidate set.
git -C "$D3/we'ird" remote set-url origin https://github.com/acme/widget.git
D3_OUT=''; D3_RC=0
D3_OUT="$(env -u REPO Q_STATE="$D3/st" PATH="$D3Q/bin:$PATH" CELL_HOME="$D3Q/home" ENV_FILE="$D3Q/keys.env" \
         OR=acme/widget SESSION="ai1935-$$" O="$D3/o" WORKDIR="$D3/we'ird" HARNESS="$D3Q/harness" HARNESS_REPO="$AI" \
         HARNESS_FETCH=0 HARNESS_REF="$Q_REF" \
         MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
         bash "$SUP" check 2>&1)"; D3_RC=$?
[ "$D3_RC" -ne 0 ] && ok "check REFUSED a DERIVED checkout path carrying a quote" \
                   || bad "check ACCEPTED a derived REPO carrying a quote — it would be interpolated into the tmux command string: $D3_OUT"
case "$D3_OUT" in
  *"must not contain a quote or shell metacharacter"*) ok "the refusal names the metacharacter guard (not an unrelated failure)" ;;
  *) bad "check refused for an UNRELATED reason, so the derived-REPO guard is unproven: $D3_OUT" ;;
esac
# …and the control: the SAME shape with a safe directory name DERIVES and proceeds, so the arm above
# proves the guard rather than "a WORKDIR-derived repo never works".
mkdir -p "$D3/fine" "$D3/st2"; ai_init_repo "$D3/fine"
git -C "$D3/fine" remote set-url origin https://github.com/acme/widget.git
D4_OUT=''; D4_RC=0
D4_OUT="$(env -u REPO Q_STATE="$D3/st2" PATH="$D3Q/bin:$PATH" CELL_HOME="$D3Q/home" ENV_FILE="$D3Q/keys.env" \
         OR=acme/widget SESSION="ai1935b-$$" O="$D3/o2" WORKDIR="$D3/fine" HARNESS="$D3Q/harness" HARNESS_REPO="$AI" \
         HARNESS_FETCH=0 HARNESS_REF="$Q_REF" \
         MIN_FREE_MB=500 DISK_MIN_FREE_MB=500 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
         bash "$SUP" check 2>&1)"; D4_RC=$?
D3F_REAL="$(cd "$D3/fine" && pwd -P)"
case "$D4_OUT" in
  *"REPO was not set — using $D3F_REAL"*) ok "the control case DERIVES a quote-free checkout (the guard is not a general refusal)" ;;
  *) bad "a quote-free derived checkout was NOT adopted, so the arm above proves nothing — $D4_OUT" ;;
esac

echo
# ── §7b) agent-infra#1989: the stop/start fence, the verb path's configuration, and doctor
# idempotency. A PRIVATE fixture (its own repo, harness and cell home): every assertion here is about
# what `start`/`stop` pass to the doctor, and a shared fixture would let another section's paths,
# sessions or leftover controller processes decide it.
say_case "#1989: stop/start fence, verb-path configuration, doctor idempotency"
W2="$T/wk2"; rm -rf "$W2"; mkdir -p "$W2/bin" "$W2/stub" "$W2/o/state/roles" "$W2/home"
seed_provider_store "$W2/home"
ai_init_repo "$W2/repo"
ai_worktree "$W2/harness"
# The harness a cell seeds is the worker DIRECTORY: the required set must be at its root (a fixture
# without it dies in `cmd_check` with "worker scripts missing"), and the doctor stub is one of them.
seed_site "$LINENO"; for f in $SEED_WORKERS; do : > "$W2/harness/$f"; done
write_doctor_stub "$W2/harness"
write_doctor_stub "$W2/o"
cat > "$W2/harness/orch-loop.sh" <<EOF
#!/bin/bash
sleep 4
EOF
chmod +x "$W2/harness/orch-loop.sh"
# `start` PROVISIONS the record step from ONE LEVEL ABOVE the harness (`$HARNESS/../record-review.sh`),
# so the fixture's copy lives there — inside the harness it is not found and `start` refuses.
cat > "$W2/record-review.sh" <<'SH'
#!/bin/bash
exit 0
SH
stub_recorder_libs "$W2"   # #4105: every DECLARED sibling
chmod +x "$W2/record-review.sh"
stub_rail "$W2"   # #2176: the rail `start` provisions beside the recorder, one above the harness
git -C "$W2/harness" add -A >/dev/null 2>&1 || true
git -C "$W2/harness" -c user.email=t@t -c user.name=t commit -q -m "1989 fixture harness" >/dev/null 2>&1 || true
W2_REF="$(git -C "$W2/harness" rev-parse HEAD 2>/dev/null || echo origin/main)"
printf '#!/bin/bash\nexit 0\n' > "$W2/bin/gh"; chmod +x "$W2/bin/gh"
stub_missing "$W2/bin" pi
# A tmux double that records every argv and models `-t =name` exact matching.
cat > "$W2/stub/tmux" <<'SH'
#!/bin/bash
S="${AI1989_STATE:?}"
printf '%s\n' "$*" >> "$S/argv"
sub="${1:-}"; shift
n=""
while [ $# -gt 0 ]; do case "$1" in -s|-t) n="$2"; shift 2 ;; *) shift ;; esac; done
n="${n#=}"
case "$sub" in
  has-session) [ -n "$n" ] && [ -f "$S/up.$n" ] && exit 0; exit 1 ;;
  new-session) [ -n "$n" ] && : > "$S/up.$n"
               # ⛔ #2306: the supersede fence used to be reached only because a flat `sleep 2` gave a
               # racing `stop` its window. The launch now returns as soon as the session appears, so
               # the arm triggers the stop INSIDE the launch — deterministic, and still exactly the
               # "a stop landed while start was running" shape it has to cover.
               [ -n "${AI1989_BUMP_GEN:-}" ] && printf '9\n' > "$AI1989_BUMP_GEN"
               exit 0 ;;
  kill-session) [ -n "$n" ] && rm -f "$S/up.$n"; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$W2/stub/tmux"
mkdir -p "$W2/st" "$W2/o/logs"
export AI1989_STATE="$W2/st"

# A `stop` that arrives DURING a start must win: the start tears down what it created and returns
# non-zero, so the stop is not silently undone by the restart completing after it. The window is real
# — the doctor's own `supervisor start` runs under a bound of up to CONTROLLER_START_TIMEOUT — and a
# process-group kill cannot close it (the restart's recorded pid is a `timeout` wrapper).
say_case "a stop arriving during a start SUPERSEDES it (the stop is not undone)"
SG="$W2/state.supersede"; rm -rf "$SG"; mkdir -p "$SG"
: > "$W2/o/state/roles/.stop-generation"
( sleep 1; printf '7\n' > "$W2/o/state/roles/.stop-generation" ) & SUP_BG=$!
SUP_SRC=0
env PATH="$W2/bin:$W2/stub:$PATH" AI1989_STATE="$SG" AI1711_SOCK="" \
    CELL_HOME="$W2/home" HOME="$W2/home" ENV_FILE="$W2/keys-env.env" \
    SESSION="ai1989-sup-$$" DOCTOR_SESSION="cell-doctor-1989" O="$W2/o" REPO="$W2/repo" HARNESS="$W2/harness" HARNESS_REPO="$AI" \
    HARNESS_FETCH=0 SCOPE=own MIN_FREE_MB=1 HARNESS_REF="$W2_REF" \
    bash "$SUP" start >"$W2/start.supersede.out" 2>&1 || SUP_SRC=$?
wait "$SUP_BG" 2>/dev/null || true
[ "$SUP_SRC" -ne 0 ] && grep -q 'a STOP arrived while this start was running' "$W2/start.supersede.out" \
  && ok "start: a stop during the start makes it ABORT (rc=$SUP_SRC) instead of undoing the stop" \
  || bad "start: a concurrent stop did not supersede the start (rc=$SUP_SRC) — $(tail -3 "$W2/start.supersede.out" | tr '\n' ' ')"
rm -f "$W2/o/state/roles/.stop-generation"

# …and the SAME fence on the "already running" branch: a live controller with no doctor is healed by
# `start`, and that heal must not outlive a concurrent stop either (otherwise it re-writes `.desired`
# and re-creates the doctor session the stop just removed).
SG2="$W2/state.supersede2"; rm -rf "$SG2"; mkdir -p "$SG2"
: > "$W2/o/state/roles/.stop-generation"
: > "$SG2/up.ai1989-busy-$$"        # the controller session already exists
SUP_SRC2=0
# ⛔ The stop is triggered from INSIDE the launch (#2306). A flat `sleep 2` in the doctor launch used
# to supply this window, and it was the only reason this arm could pass: with the launch returning as
# soon as tmux reports the session, a `( sleep 1; bump )` race would land AFTER the fence had already
# been checked — green on the clock, not on the fence.
env PATH="$W2/bin:$W2/stub:$PATH" AI1989_STATE="$SG2" AI1711_SOCK="" \
    AI1989_BUMP_GEN="$W2/o/state/roles/.stop-generation" \
    CELL_HOME="$W2/home" HOME="$W2/home" ENV_FILE="$W2/keys-env.env" \
    SESSION="ai1989-busy-$$" O="$W2/o" REPO="$W2/repo" HARNESS="$W2/harness" HARNESS_REPO="$AI" \
    HARNESS_FETCH=0 SCOPE=own MIN_FREE_MB=1 HARNESS_REF="$W2_REF" \
    bash "$SUP" start >"$W2/start.supersede2.out" 2>&1 || SUP_SRC2=$?
[ "$SUP_SRC2" -ne 0 ] && grep -q 'a STOP arrived while this start was running' "$W2/start.supersede2.out" \
  && ok "start: the 'already running' heal is fenced too (rc=$SUP_SRC2, not a silent re-arm)" \
  || bad "start: the already-running heal ignored a concurrent stop (rc=$SUP_SRC2) — $(tail -2 "$W2/start.supersede2.out" | tr '\n' ' ')"
rm -f "$W2/o/state/roles/.stop-generation"

# ⛔ DOCTOR_SESSION must be CARRIED into the loop's command string, like SESSION. A tmux session is
# served from the SERVER's environment, so on a pre-existing server the operator's custom name is
# otherwise dropped — and the loop's own `supervisor start` restart re-derives `cell-doctor`, finds no
# session under that name, and spawns a SECOND loop: two loops on one state dir (reap/merge at double
# rate), which `stop` on the custom name cannot end.
say_case "the doctor loop's command string carries DOCTOR_SESSION (agent-infra#1989)"
# ⛔ The DOCTOR_SESSION carry must be asserted on a start that COMPLETES: the supersede arms above abort
# before the doctor loop is launched, so their argv proves nothing about it.
DOS="$W2/state.docsession"; rm -rf "$DOS"; mkdir -p "$DOS"
env PATH="$W2/bin:$W2/stub:$PATH" AI1989_STATE="$DOS" CELL_HOME="$W2/home" HOME="$W2/home" \
    ENV_FILE="$W2/keys-env.env" SESSION="ai1989-doc-$$" DOCTOR_SESSION="cell-doctor-1989" \
    O="$W2/o" REPO="$W2/repo" HARNESS="$W2/harness" HARNESS_REPO="$AI" \
    HARNESS_FETCH=0 SCOPE=own MIN_FREE_MB=1 HARNESS_REF="$W2_REF" \
    bash "$SUP" start >"$W2/start.docsession.out" 2>&1 || true
grep -q "DOCTOR_SESSION='cell-doctor-1989'" "$DOS/argv" 2>/dev/null \
  && ok "start: the doctor loop's command string carries the operator's DOCTOR_SESSION" \
  || bad "start: DOCTOR_SESSION was not carried into the doctor loop's command string — argv=$(tr '\n' '|' < "$DOS/argv" 2>/dev/null | cut -c1-400)"
rm -f "$W2/o/state/roles/.desired"

say_case "a manual role verb carries SCOPE/ENV_FILE/DOCTOR_SESSION/HARNESS_* to the doctor (#1989)"
RV="$W2/verb"; mkdir -p "$RV/o"
cat > "$RV/o/cloud-cell-doctor.sh" <<'SH'
#!/bin/bash
{ printf 'SCOPE=%s\n' "${SCOPE:-}"; printf 'ENV_FILE=%s\n' "${ENV_FILE:-}"
  printf 'DOCTOR_SESSION=%s\n' "${DOCTOR_SESSION:-}"; printf 'HARNESS_REF=%s\n' "${HARNESS_REF:-}"
  printf 'HARNESS_REPO=%s\n' "${HARNESS_REPO:-}"; } > "${VERB_OUT:?}"
exit 0
SH
chmod +x "$RV/o/cloud-cell-doctor.sh"
env PATH="$W2/bin:$W2/stub:$PATH" CELL_HOME="$W2/home" HOME="$W2/home" \
    ENV_FILE="$W2/keys-verb.env" SESSION="ai1989-verb-$$" DOCTOR_SESSION="verb-doctor" \
    O="$RV/o" REPO="$W2/repo" HARNESS_REPO="$AI" HARNESS_REF=origin/main SCOPE=own VERB_OUT="$RV/env" \
    bash "$SUP" merge >"$RV/out" 2>&1 || true
for want in "SCOPE=own" "ENV_FILE=$W2/keys-verb.env" "DOCTOR_SESSION=verb-doctor" "HARNESS_REF=origin/main"; do
  grep -qxF -- "$want" "$RV/env" 2>/dev/null \
    && ok "verb: the doctor was handed '$want'" \
    || bad "verb: the doctor was NOT handed '$want' — $(tr '\n' ' ' < "$RV/env" 2>/dev/null)"
done

# ⛔ The restart's baseline is the generation the DOCTOR observed, not the one `start` reads after its
# own startup: a `stop` landing between the launch and that read would otherwise be invisible and the
# restart would complete after the stop. `STOP_GENERATION_AT_LAUNCH` is how the doctor hands it over.
say_case "a restart acts under the generation its launcher observed (#1989)"
: > "$W2/o/state/roles/.stop-generation"
printf '5\n' > "$W2/o/state/roles/.stop-generation"          # the doctor's observed generation
printf '6\n' > "$W2/o/state/roles/.stop-generation"          # ...and a stop has since landed
RSRC=0; HSTATE="$W2/state.handoff"; rm -rf "$HSTATE"; mkdir -p "$HSTATE"
env PATH="$W2/bin:$W2/stub:$PATH" AI1989_STATE="$HSTATE" AI1711_SOCK="" \
    CELL_HOME="$W2/home" HOME="$W2/home" ENV_FILE="$W2/keys-env.env" \
    SESSION="ai1989-handoff-$$" O="$W2/o" REPO="$W2/repo" HARNESS="$W2/harness" HARNESS_REPO="$AI" \
    HARNESS_FETCH=0 SCOPE=own MIN_FREE_MB=1 HARNESS_REF="$W2_REF" STOP_GENERATION_AT_LAUNCH=5 \
    bash "$SUP" start >"$W2/start.handoff.out" 2>&1 || RSRC=$?
[ "$RSRC" -ne 0 ] && grep -q 'a STOP arrived while this start was running' "$W2/start.handoff.out" \
  && ok "start: a handed-over generation makes the stop visible even if the read raced it" \
  || bad "start: the handed generation was ignored (rc=$RSRC) — $(tail -2 "$W2/start.handoff.out" | tr '\n' ' ')"
# …and the handoff only ever TIGHTENS: a launcher-passed generation that matches still starts.
rm -f "$W2/o/state/roles/.stop-generation"

# ⛔ `start`'s doctor idempotency must rest on the LOOP RECORD, not only on the tmux session: after a
# tmux server restart the session is gone while the loop survives as an orphan, and that orphan's own
# restart (`supervisor start`) would create a SECOND loop — which overwrites `loop.pid` and hides the
# orphan from `stop`/`status`.
say_case "start does not spawn a second doctor when the loop SURVIVES without its session (#1989)"
LA="$W2/loopalive"; rm -rf "$LA"; mkdir -p "$LA/o/state/roles" "$LA/home" "$LA/st" "$LA/h"
seed_provider_store "$LA/home"
# ⛔ Its OWN harness, not the section's. `start` refuses when a live `<shell> <harness>/orch-loop.sh` is
# on the box and is not provably this state dir's, and the section's `$W2/harness` path is shared with
# every other case here — a leftover fixture controller from an earlier one made THIS case report a
# false regression about a loop record (measured red on CI, green locally). The assertion is about the
# loop record, so the harness path it is scanned against must be private to it.
cp -a "$W2/harness/." "$LA/h/"
# …plus the record step, which `start` provisions from ONE LEVEL ABOVE the harness (`$HARNESS/../`).
cp -a "$W2/record-review.sh" "$LA/record-review.sh"; cp -a "$W2/lib" "$LA/lib"; stub_rail "$LA"   # #2176
cat > "$LA/o/cloud-cell-doctor.sh" <<'SH'
#!/bin/bash
[ "${1:-}" = loop ] && exec sleep 30
exit 0
SH
chmod +x "$LA/o/cloud-cell-doctor.sh"
# A live loop process with a matching identity record, and NO tmux session at all.
bash -c 'exec sleep 60' & LAPID=$!
la_ident="$(sed 's/.*) //' "/proc/$LAPID/stat" 2>/dev/null | awk '{print $20}')"
case "$la_ident" in ''|*[!0-9]*) la_ident="$(ps -p "$LAPID" -o lstart= 2>/dev/null)" ;; *) la_ident="proc:$la_ident" ;; esac
printf '%s\n' "$LAPID" > "$LA/o/state/roles/loop.pid"
printf '%s|%s\n' "$LAPID" "$la_ident" > "$LA/o/state/roles/loop.ident"
LARC=0
env PATH="$W2/bin:$W2/stub:$PATH" AI1989_STATE="$LA/st" AI1711_SOCK="" \
    CELL_HOME="$LA/home" HOME="$LA/home" ENV_FILE="$W2/keys-verb.env" \
    SESSION="ai1989-loopalive-$$" O="$LA/o" REPO="$W2/repo" HARNESS="$LA/h" HARNESS_REPO="$AI" \
    HARNESS_FETCH=0 SCOPE=own MIN_FREE_MB=1 HARNESS_REF="$W2_REF" \
    bash "$SUP" start >"$LA/out" 2>&1 || LARC=$?
alive_after=0; kill -0 "$LAPID" 2>/dev/null && alive_after=1
kill -KILL "$LAPID" 2>/dev/null || true
# `has-session -t =cell-doctor` appears either way; what must NOT appear is a NEW SESSION for it.
newdoc=0; grep -qE 'new-session.*-s cell-doctor( |$)' "$LA/st/argv" 2>/dev/null && newdoc=1
[ "$LARC" -eq 0 ] && [ "$newdoc" = 0 ] \
  && ok "start: a live loop record with no session is treated as RUNNING (no second doctor session)" \
  || bad "start: a surviving loop was ignored (rc=$LARC, new doctor session=$newdoc) — $(tail -2 "$LA/out" | tr '\n' ' ') // live matches: $(ps -eo pid=,ppid=,command= 2>/dev/null | awk -v a="$LA/o/orch-loop.sh" -v h="$LA/h/orch-loop.sh" '{ c=$0; sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/,"",c); n=split(c,t," "); if (n>=2 && (t[2]==a || t[2]==h)) print $1" "t[2] }' | tr '\n' ' ')"

# ── the fixture's worker seed must not drift from the supervisor's requirement ─────────────────
# Adding two workers (#2029: lane-merge.sh, merge-rate.sh) to cmd_check's required list surfaced as 52
# unrelated `start` failures instead of ONE assertion naming the drift. This is that assertion: it
# reads the list out of the SHIPPED supervisor and compares it with the fixture's seed above.
# Every fixture seeds $SEED_WORKERS (derived at the top from the SHIPPED supervisor), so the drift is
# impossible by construction. Two things can still go wrong, and both are asserted here:
#   (a) a NEW fixture hand-writes its own list instead of using $SEED_WORKERS — caught by the literal
#       grep below (a `for … in <names>` line that mentions a worker);
#   (b) the number of sites that actually ran is not the number we expect — so a site that stops
#       executing (an early `return`, a moved block) is noticed rather than silently unvisited.
# ⛔ ANY hand-written worker list, not just one that happens to name orch-loop.sh/claims.sh: an
# allow-list of two names is dodgeable by a list that omits both (reviewer finding, P2, verified) —
# `for f in lane.sh chain-merge.sh …; do` slipped through while this guard reported green. The signature
# of a seed list is TWO OR MORE literal `*.sh` names on one `for … in` line; globs (`"$HERE"/*.sh`) and
# the derived form cannot match it. ⛔ NOT line-anchored: a maintainer copying the house style writes
# `seed_site "$LINENO"; for f in lane.sh chain-merge.sh; do` — anchored, that read as CLEAN (the count
# half still matched, so the guard was green over a fixture seeding 2 of 12 workers). Verified by the
# verifier's mutation; unanchored it is caught.
# (comments are stripped first: this guard's own explanation quotes the shape it forbids, and a
# `\`-continuation is joined so a list wrapped across lines cannot hide.) ⛔ THE SHAPE FILTER WAS
# DODGEABLE THREE MORE WAYS — an UPPERCASE loop variable, a QUOTED list, and a list wrapped across
# lines all read as clean (reviewer finding, measured against the shipped regex). So the test is now
# "does any `for … in` line outside a comment name two or more `*.sh` files", which covers all three and
# does not depend on the variable's name or on quoting.
NOCOMMENT_SEEDS="$(grep -vE '^[[:space:]]*#' "${BASH_SOURCE[0]}" \
                   | sed -e ':a' -e '/\\$/N; s/\\\n//' -e 'ta')"
LITERAL_SEEDS="$(printf '%s\n' "$NOCOMMENT_SEEDS" | awk '
  /for [A-Za-z_][A-Za-z0-9_]* in / && $0 !~ /\$SEED_WORKERS/ {
    if (gsub(/\.sh/, ".sh") >= 2) c++
  } END { print c + 0 }')"
# The expected site count is READ from this file, not written down: a hardcoded number would false-block
# the next section that adds a fixture (a category-B cost), while the occurrence count still catches
# the failure that matters — a site that exists but did not RUN (early return, moved block).
SEED_DECLARED="$(grep -c 'for f in \$SEED_WORKERS' "${BASH_SOURCE[0]}")"
SEED_RAN="$(sort -u "$SEED_LOG" 2>/dev/null | wc -l | tr -d ' ')"
if [ "$LITERAL_SEEDS" -eq 0 ] && [ "$SEED_RAN" -eq "$SEED_DECLARED" ]; then
  ok "all $SEED_DECLARED worker-seed sites ran and seeded the set DERIVED from the shipped supervisor"
else
  bad "a fixture hand-writes its own worker list ($LITERAL_SEEDS literal seed line(s)) or a site did not run (ran=$SEED_RAN, declared $SEED_DECLARED) — seed \$SEED_WORKERS instead"
fi
# ── 12) #2235 — a global `GH_REPO` must not reach the controller ────────────────────────────────
# THE DEFECT. gh's resolution is flag > `GH_REPO` > the local checkout, and `gh help environment`
# says of `GH_REPO`: "specify the GitHub repository … for commands that otherwise operate on a local
# repository" — it REPLACES the checkout's answer for every call that omits `--repo`. Measured twice
# in one session (2026-10-20/21) on cells whose keys.env exported `GH_REPO=daniel-ospina/tortoise`:
#
#   admin-merge: ✅ PR #2232 is ALREADY MERGED (state=MERGED, mergedAt=2026-09-04T09:11:01Z)
#                — duplicate execution is a NO-OP: no CI work, no evidence comment, no merge attempt
#
# a September tortoise PR, exit 0, over an OPEN agent-infra one; four PRs looked "already merged"
# while unmerged on origin/main.
#
# WHAT IS PINNED HERE, and why both halves:
#   (i) DISAGREEMENT IS A REFUSAL that names both repos. A cell must not start on a config whose every
#       rail verdict would be about a repo nobody is looking at.
#   (ii) AGREEMENT IS NOT A LICENCE TO DELIVER IT. The value is stripped inside the CONTROLLER'S OWN
#       command string (where `$ENV_FILE` is re-sourced), because the check alone is bypassed by any
#       path that creates a session without calling it — and because a global export buys nothing
#       once the rails resolve their own repo by evidence.
say_case "#2235: GH_REPO in the cell env — a foreign repo is refused, a matching one is stripped"
GH2235="$T/gh2235-repo"
# A real checkout fixture: the conformance subject is `git remote get-url origin` of the tree the
# controller runs in, which `ai_init_repo` gives a tortoise origin (the family every fixture uses).
ai_init_repo "$GH2235"
printf 'DEEPSEEK_API_KEY=x\n' > "$T/keys.env"
sup_gh2235() { # <gh-repo-value>
  SUP_OUT="$(CELL_HOME="$T/home" ENV_FILE="$T/keys.env" SESSION="ai2235-test-$$" O="$T/o2235" \
             REPO="$GH2235" HARNESS_REPO="$AI" HARNESS_FETCH=0 GH_REPO="$1" \
             bash "$SUP" start 2>&1)"
  SUP_RC=$?
}
sup_gh2235 "daniel-ospina/agent-infra"
[ "$SUP_RC" -ne 0 ] \
  && ok "start: a GH_REPO naming ANOTHER repo is refused (rc=$SUP_RC)" \
  || bad "start: a foreign GH_REPO was accepted (rc=$SUP_RC) — output: $(printf '%s' "$SUP_OUT" | tail -2 | tr '\n' ' ')"
case "$SUP_OUT" in
  *"DIFFERENT repository"*) ok "start: …and the refusal says the repos differ" ;;
  *) bad "start: …but the refusal does not name the disagreement — output: $(printf '%s' "$SUP_OUT" | tail -2 | tr '\n' ' ')" ;;
esac
case "$SUP_OUT" in
  *daniel-ospina/agent-infra*) : ;; *) bad "start: …does not name GH_REPO's value" ;; esac
case "$SUP_OUT" in
  *daniel-ospina/tortoise*) ok "start: …and names the checkout's repo too" ;;
  *) bad "start: …does not name the checkout's repo — output: $(printf '%s' "$SUP_OUT" | tail -3 | tr '\n' ' ')" ;;
esac

sup_gh2235 "daniel-ospina/tortoise"
case "$SUP_OUT" in
  *"DIFFERENT repository"*) bad "start: a GH_REPO naming the SAME repo was refused (case-insensitive match required)" ;;
  *) ok "start: a GH_REPO naming the SAME repo is not refused for that reason" ;;
esac
case "$SUP_OUT" in
  *"names this checkout's repo"*) ok "start: …and the redundant export is REPORTED, not silently accepted" ;;
  *) bad "start: …but a redundant global export passes silently — output: $(printf '%s' "$SUP_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
# (ii) THE STRIP LIVES IN THE SESSION COMMAND STRING. A source-level pin is the honest instrument
# here: the alternative is asserting through a live tmux server, which this suite only does behind its
# optional real-tmux half. BOTH session creators (controller + doctor) must carry it, so the count is
# pinned at 2 — a strip added to one and forgotten in the other is the half-fix this catches.
# ⛔ THE MATCH IS ANCHORED TO A QUOTED COMMAND STRING (`^\s*"set -a;`), NOT A BARE SUBSTRING (#2235
# review P2). A bare `grep -c 'set +a; unset GH_REPO'` is satisfied by a COMMENT: a mutated copy with
# the doctor's strip removed and one comment line added still passed, and it reported ✅ for
# `cloud-cell-quiesce.sh` whose session command had become EMPTY (a comment inside a `\`-continuation
# ends the command). Anchorless counts measure spelling, not effect.
# ⛔ WHAT IS MATCHED IS THE ORDER OF TWO EFFECTS, NOT TOKEN ADJACENCY: `set +a;` before `unset GH_REPO`.
# A `.*` sits between them because other re-asserts legitimately land there — main's
# `set +a; export ORCH_FOREGROUND=0; unset GH_REPO` (#2402) inserted one, and a pattern pinned to
# `set +a; unset GH_REPO` contiguously then read the doctor's strip as ABSENT and reddened this arm
# on a correct merge. The anchor that defeats the comment hazard is the START of the line (the quoted
# command string), which is unchanged; the tokens in between are not the property under test.
GH_STRIP_RE='^[[:space:]]*"set -a;.*set \+a;.*unset GH_REPO'
GH_STRIPS="$(grep -cE "$GH_STRIP_RE" "$SUP" 2>/dev/null || true)"
[ "${GH_STRIPS:-0}" = "2" ] \
  && ok "the controller AND the doctor session strip GH_REPO after re-sourcing \$ENV_FILE (2 quoted command strings)" \
  || bad "only ${GH_STRIPS:-0} session creator(s) carry the strip in a QUOTED COMMAND STRING (want 2) — the leak survives in the other"
# (ii-b) THE THIRD SESSION CREATOR. Counting $SUP alone was BLIND to the path that does not go
# through the supervisor at all: `cloud-cell-quiesce.sh` builds its own `tmux new-session` and
# re-sources $ENV_FILE in it, so a global export re-armed there exactly as it did here. The leak
# is per-session, so every place that CREATES a session must carry the strip — not just the one
# whose file this suite happens to grep.
QUIESCE="$(dirname "$SUP")/cloud-cell-quiesce.sh"
if [ -f "$QUIESCE" ]; then
  Q_STRIPS="$(grep -cE '^[[:space:]]*"set -a;.*set \+a; unset GH_REPO' "$QUIESCE" 2>/dev/null || true)"
  [ "${Q_STRIPS:-0}" -ge 1 ] \
    && ok "cloud-cell-quiesce.sh strips GH_REPO in the session it builds itself" \
    || bad "cloud-cell-quiesce.sh re-sources \$ENV_FILE into a new session with NO GH_REPO strip — the leak survives on that path"
  # A COMMENT between `tmux new-session … \` and the command string ENDS THE COMMAND (a
  # backslash-newline is joined lexically), so tmux starts a bare shell with no argv at all. Pin
  # the shape: the line that opens the session must be followed by a line that STARTS with the
  # quoted command — an indented `#` in between is the regression this catches.
  if awk '/tmux new-session -d -s orch/{getline nxt; if (nxt ~ /^[[:space:]]*"/) ok=1; else ok=0; exit} END{exit !ok}' "$QUIESCE" 2>/dev/null; then
    ok "cloud-cell-quiesce.sh: the session command is the IMMEDIATE continuation of tmux new-session"
  else
    bad "cloud-cell-quiesce.sh: a line sits between 'tmux new-session' and its command string — the command is cut off and tmux starts a BARE SHELL"
  fi
else
  bad "cloud-cell-quiesce.sh not found beside the supervisor — the third session creator cannot be checked"
fi
# (ii-c) EVERY SESSION CREATOR IN THE REPO, NOT THE ONES THIS TEST KNOWS BY NAME. Naming files is
# how `deploy-crossbox.sh` was missed: it creates the controller session and re-sources keys.env
# under `set -a` too (it is SHIPPED — `pi-bootstrap/setup.sh`'s fleet_srcs — and on that path the
# leak turns every `merge-one.sh` attempt into a REFUSAL, so PRs PARK). So the sweep is by
# PROPERTY: any non-test script that opens a tmux session and sources keys.env in it must carry
# the strip once per such command string. A fifth creator cannot be forgotten this way.
CREATORS="$(grep -rlE 'tmux new-session' --include='*.sh' "$(dirname "$SUP")" 2>/dev/null \
  | grep -v '\.test\.sh$' | xargs grep -lE 'keys\.env|ENV_FILE' 2>/dev/null || true)"
MISSING=""; NCREATORS=0
for _c in $CREATORS; do
  # ⛔ THE TWO PATTERNS MUST MATCH THE SAME POPULATION (#2235 review round 3). The first cut
  # counted `keys.env` on the left and the strip on the right, so every creator that sources
  # `$ENV_FILE` (the supervisor and quiesce do) had `sessions=0` and could NEVER pass — a
  # permanently-red gate, which is worse than none: a real regression would hide inside it. And a
  # file that has no session command string at all (a mention in a comment) has nothing to
  # require, so it is SKIPPED, not failed.
  _want="$(grep -cE '^[[:space:]]*"set -a;.*(\$ENV_FILE|keys\.env)' "$_c" 2>/dev/null || true)"
  [ "${_want:-0}" -ge 1 ] || continue
  NCREATORS=$((NCREATORS + 1))
  _got="$(grep -cE "$GH_STRIP_RE" "$_c" 2>/dev/null || true)"
  if [ "${_got:-0}" -lt "${_want:-0}" ]; then
    MISSING="$MISSING $(basename "$_c")(strip=${_got:-0}/sessions=${_want:-0})"
  fi
done
if [ "$NCREATORS" -ge 3 ] && [ -z "$MISSING" ]; then
  ok "every session creator in scripts/ that re-sources keys.env/\$ENV_FILE strips GH_REPO ($NCREATORS files)"
else
  bad "session creator(s) without the GH_REPO strip:$MISSING (session creators scanned: $NCREATORS) — gh would answer for the leaked repo in each"
fi

# NOTE: `cloud-cell-bringup.sh::check_repo` carries the same rule for the CHECK path (it is where
# `--check` prints CELL READY). ⛔ IT IS NOT EXERCISED BY THE BRING-UP SUITE: that suite's fixture
# clone is `mkdir -p "$T/cell/.git"` with NO origin remote, so `[ -n "${GH_REPO:-}" ]` inside the
# check can never be true there — the `unset GH_REPO` this suite added makes certain of it. The
# block is covered by reading only, which is why it is kept minimal (one `git remote get-url origin`,
# one slug compare, one `die`); a test would need a git stub that shadows the very command the check
# reads. Stated as a residual rather than claimed as covered (#2235 review P1).
# ═══════════════════════════════════════════════════════════════════════════════════════════════
# keys.env cannot override a bound the INSTALLER validated (review P1, #2402)
# ═══════════════════════════════════════════════════════════════════════════════════════════════
# The unit renders `CONTROLLER_ORPHAN_TIMEOUT` / `CONTROLLER_HANDOVER_TIMEOUT` into its ENVIRONMENT so the
# supervisor reads the values the installer proved fit StartLimitBurst inside StartLimitIntervalSec. But
# `source_env_file` runs with `set -a`, so a `CONTROLLER_ORPHAN_TIMEOUT=3600` line in keys.env replaced the
# validated 60 — and at 3600 the burst can never fill (3 x (3600+15) >> 300 s), so the unit restarted
# forever while the template, the installer, the doc and `--status` all printed 60: exactly the pre-fix
# state the arithmetic exists to remove. The re-assert is the same caller-describes-the-caller shape
# ORCH_FOREGROUND already had; it is pinned structurally because a behavioural arm would have to park on
# the very wait it bounds.
say_case "keys.env cannot override the validated controller bounds (the caller's values survive the source)"
_src_block="$(awk '/^ORCH_FOREGROUND_IN=/,/^export HOME=/' "$SUP" 2>/dev/null)"
grep -q '^source_env_file' <<<"$_src_block" \
  && ok 'env-file override: the snapshot/restore block straddles the source (non-vacuous)' \
  || bad 'env-file override: the re-assert block does not surround source_env_file'
# CONTROLLER_UNIT is the fourth member: the template renders the name, so a keys.env line must not re-point it
# (review P1 round 14, #2402 — `stop` printed success with no systemctl call while the enabled unit kept the
# controller alive, and `start` launched a tmux controller beside it).
for _v in ORCH_FOREGROUND ORCH_AUTOMATED_RESTART CONTROLLER_ORPHAN_TIMEOUT CONTROLLER_HANDOVER_TIMEOUT CONTROLLER_UNIT \
          SYSTEMCTL CONTROLLER_SYSTEM_UNIT_DIR CONTROLLER_USER_UNIT_DIR; do
  grep -q "^${_v}_IN=" <<<"$_src_block" \
    && ok "env-file override: $_v is SNAPSHOTTED before the source" \
    || bad "env-file override: $_v is not snapshotted — a keys.env line would silently replace the value the installer validated"
  grep -q "${_v}=\"\$${_v}_IN\"" <<<"$_src_block" \
    && ok "env-file override: $_v is re-asserted AFTER the source" \
    || bad "env-file override: $_v is not restored after source_env_file — keys.env can still win"
done
# ⛔ CONTROLLER_INVOKER_HOME IS THE FOURTH OF THAT FAMILY BUT SITS OUTSIDE THE BLOCK ABOVE (it is captured
# at :315, before ORCH_FOREGROUND_IN, so the awk range cannot see it). Pinned directly, or its fence can be
# deleted with every arm above still green. RED on revert: the `$CONTROLLER_INVOKER_HOME_IN` assignment goes.
grep -q 'CONTROLLER_INVOKER_HOME="$CONTROLLER_INVOKER_HOME_IN"' "$SUP" \
  && ok 'env-file override: CONTROLLER_INVOKER_HOME is re-asserted after the source' \
  || bad 'env-file override: CONTROLLER_INVOKER_HOME is not restored after source_env_file — keys.env can re-point the directory every unit reader uses'

# ⛔ THE UNIT'S DIRECTORY IS SEARCHED, NOT GUESSED FROM THE CALLER'S HOME (review P1 round 18/19, #2402).
# `$HOME` at read time is the INVOKER's; the doctor's session forces `HOME=$CELL_HOME`, while an operator's
# standalone install wrote the unit under the OPERATOR's home. With `CELL_HOME != $HOME` the doctor found
# nothing, skipped the service branch and launched a tmux controller BESIDE the enabled unit (#1761).
# ⛔ THE PIN MUST NAME THE CANDIDATES, NOT THE FUNCTIONS (review P1 round 19, #2402 / D). The first version
# grepped `controller_user_unit_dirs` and `passwd_home` — strings that survive deletion of every passwd
# candidate, because the functions remain. Mutation-verified by the reviewer: deleting both passwd lines left
# this suite at PASS=481 FAIL=0, a pin with no state in which it fails. These greps name the assignments, so
# deleting either candidate reds its arm.
grep -q 'h="\$(passwd_home "\$(id -u)")"' "$SUP" \
  && ok 'unit lookup: the invoking uid passwd home is a candidate (the directory systemctl --user reads)' \
  || bad 'unit lookup: the invoking uid passwd home is GONE from the candidate list — a doctor running under HOME=$CELL_HOME cannot see the operator install again'
grep -q 'h="\$(passwd_home "\${SUDO_USER:-}")"' "$SUP" \
  && ok 'unit lookup: SUDO_USER passwd home is a candidate (so sudo does not hide the operator unit)' \
  || bad 'unit lookup: the SUDO_USER passwd home is GONE from the candidate list — sudo bash … --status goes back to answering over root home'
grep -q 'getent passwd "\$1"' "$SUP" \
  && ok 'unit lookup: passwd_home reads the database, so neither `export HOME=$CELL_HOME` nor sudo can re-point it' \
  || bad 'unit lookup: passwd_home does not read the passwd database — the caller environment decides again'
grep -q 'dirname "\$_UNIT_PATH")" != ' "$SUP" \
  && ok 'unit lookup: the manager scope is taken from the resolved copy (any user dir), not one guessed path' \
  || bad 'unit lookup: the scope is decided by comparing against one guessed user directory — a unit found in another candidate would be addressed on the SYSTEM manager'
# ⛔ THE FENCE ON THE TWO UNIT DIRECTORIES MUST BE UNCONDITIONAL (review P1 round 19, #2402 / B). The
# timeout siblings keep `[ -z "$_IN" ] ||` because an unset timeout legitimately comes from the env file; a
# DIRECTORY has no such reading (its default is computed downstream), so the conditional form restored
# nothing when nobody supplied a value — which is every production caller. The fence was inert.
grep -qE '^CONTROLLER_SYSTEM_UNIT_DIR="\$CONTROLLER_SYSTEM_UNIT_DIR_IN"$' "$SUP" && grep -qE '^CONTROLLER_USER_UNIT_DIR="\$CONTROLLER_USER_UNIT_DIR_IN"$' "$SUP" \
  && ok 'env-file override: the two unit DIRECTORIES are re-asserted UNCONDITIONALLY, so keys.env cannot re-point the search' \
  || bad 'env-file override: the unit directories are re-asserted only when the caller supplied one — a keys.env line still hides the installed unit (the fence is inert)'
# ⛔ AND `PS_BIN` DECIDES WHICH PIDS `stop` MAY SIGNAL (review P1 round 19, #2402 / B): its age answer feeds
# `lock_controller_pid`, so a keys.env stub makes a recycled pid that merely looks like the controller look
# like the lock owner and get TERM/KILL. RED on revert: the snapshot or the restore is deleted.
if grep -q '^PS_BIN_IN="\${PS_BIN:-}"' "$SUP" && grep -qE '^PS_BIN="\$PS_BIN_IN"$' "$SUP"; then
  ok 'env-file override: PS_BIN is snapshotted and restored, so keys.env cannot forge the process-age rule behind stop'
else
  bad 'env-file override: PS_BIN is unfenced — a keys.env stub can forge the age rule and have stop signal a pid that is not the controller'
fi
# ⛔ ORCH_FOREGROUND DESCRIBES THE CALLER, AND THESE CALLERS ARE NOT THE SERVICE MANAGER (review P1 round 18,
# #2402). The unit exports =1 and every lane shell inherits it through the tmux server it created, so an
# unpinned `start` either parks against the handover bound and reports a false failure (`harness up`) or
# `exec`s the loop outside the unit's cgroup (`orchestrator-bringup.sh`).
grep -q 'ORCH_FOREGROUND=0 hu_run' "$HERE/harness-up" \
  && ok 'caller pin: harness-up starts the supervisor with ORCH_FOREGROUND=0, so an inherited =1 cannot ride in' \
  || bad 'caller pin: harness-up starts the supervisor WITHOUT the ORCH_FOREGROUND=0 pin'
grep -q 'env ORCH_FOREGROUND=0 bash "\$SUPERVISOR" start' "$HERE/orchestrator-bringup.sh" \
  && ok 'caller pin: orchestrator-bringup.sh starts the supervisor with ORCH_FOREGROUND=0, so an inherited =1 cannot ride in' \
  || bad 'caller pin: orchestrator-bringup.sh starts the supervisor WITHOUT the ORCH_FOREGROUND=0 pin — an inherited =1 execs the loop outside the unit cgroup'
# ⛔ AND THE LAST TWO CALLERS (review P1 round 19, #2402 / C, and P2 / D). `cloud-cell-quiesce.sh` is the
# worst one to leave unpinned — it STOPS the unit a few lines before this `start`, so the foreground branch
# has nothing to hand over to and execs the loop inside quiesce's own child, outside the unit's cgroup, while
# quiesce's own "exactly one orch-loop" assertions still pass and it prints DONE. `watchdog-loop.sh` carries
# the pin already; it had no arm, so deleting it left every suite green.
grep -q 'ORCH_FOREGROUND=0 \\' "$HERE/cloud-cell-quiesce.sh" \
  && ok 'caller pin: cloud-cell-quiesce.sh starts the supervisor with ORCH_FOREGROUND=0 (it stops the unit first, so an inherited =1 would exec a dispatcher outside the cgroup)' \
  || bad 'caller pin: cloud-cell-quiesce.sh starts the supervisor WITHOUT the ORCH_FOREGROUND=0 pin — an inherited =1 leaves an unsupervised dispatcher behind a DONE report'
grep -q 'ORCH_FOREGROUND=0' "$HERE/orchestrator-harness/watchdog-loop.sh" \
  && ok 'caller pin: watchdog-loop.sh starts the supervisor with ORCH_FOREGROUND=0' \
  || bad 'caller pin: watchdog-loop.sh lost its ORCH_FOREGROUND=0 pin — an inherited =1 changes what its start does'
# ⏱ THE ANTI-ROT PIN FOR THE SERVICE-MANAGED AUTOMATED RESTART (review P1, #2402). The doctor's restart arm
# sets ORCH_AUTOMATED_RESTART=1; `cmd_start` refuses to re-arm a unit the manager reports not active under
# it and answers rc 4 — its own outcome, which the doctor records as NOT LAUNCHED rather than as a failure.
# Both halves are behavioural arms in install-controller-service.test.sh §C and cloud-cell-doctor.test.sh;
# this pin fails if either end of the contract is deleted here.
grep -q 'ORCH_AUTOMATED_RESTART' "$SUP" && grep -q '          return 4' "$SUP" \
  && ok 'automated restart: the supervisor carries the fence and its rc=4 outcome' \
  || bad 'automated restart: the ORCH_AUTOMATED_RESTART fence (or its rc=4 outcome) is gone from the supervisor'
# ⏱ THE DOCTOR'S `ORCH_FOREGROUND=0` PIN MUST BE EXPORTED (review P2 round 9, #2402). A bare assignment
# holds only by two accidents — an inherited export attribute (the case the pin exists to defeat) or the
# child's own `:-0` default — so neither is the guarantee. RED on revert: `export` removed → the grep misses.
grep -q 'set +a; export ORCH_FOREGROUND=0;' "$SUP" \
  && ok 'doctor: the ORCH_FOREGROUND=0 pin is EXPORTED, so an inherited =1 cannot ride into the doctor session' \
  || bad 'doctor: ORCH_FOREGROUND=0 is a bare assignment — it holds only by an inherited export attribute or the child default, neither of which is the pin'
# ⛔ NO "already running" ANSWER IN SERVICE MODE (review P2 round 11, #2402). `foreground_handover` returns 0
# when the controller it waited for is GONE, so a `say "already running …"` placed AFTER it announced a pid
# that no longer exists and returned 0 without launching anything — a clean pass over a cell with no
# dispatcher. Every such answer must therefore sit in the NON-foreground arm of its branch (an `else`),
# never on the path the handover returns to. RED on revert: putting the `say` back after the handover leaves
# it outside an `else` and this pin reports the line.
say_case 'every "already running" answer sits in the NON-foreground arm (service mode falls through to launch)'
_ar_bad="$(awk '
  { line[NR] = $0 }
  END {
    for (i = 1; i <= NR; i++) {
      if (line[i] !~ /say "already running/) continue
      found = 0
      for (j = i - 1; j >= 1 && j >= i - 9; j--) {
        # The answer is correct if it sits in the NON-foreground arm, which this file spells two ways: an
        # `else` after a foreground test, or a branch whose own condition requires `ORCH_FOREGROUND != 1`.
        if (line[j] ~ /^[[:space:]]*else[[:space:]]*$/) { found = 1; break }
        if (line[j] ~ /ORCH_FOREGROUND/ && line[j] ~ /!= 1/) { found = 1; break }
      }
      if (!found) printf "%d ", i
    }
  }
' "$SUP")"
[ -z "$_ar_bad" ] \
  && ok 'service mode: no "already running" answer is reachable after a completed handover' \
  || bad "service mode: an \"already running\" answer sits on the handover path (lines: $_ar_bad) — after the handover the controller is GONE, so this reports a dead pid and exits 0 without launching"

# ── the scheduled layer's PLACEMENT (agent-infra#1864) ───────────────────────────────────────
# ⛔ POSITION, NOT PRESENCE. `scheduler_ensure` must run inside cmd_start and BEFORE the
# already-running early return: `start` is the cell's own "the cell is now alive" signal, and the
# common start-after-stop path hits that return — so a loop that died while the controller lived is
# revived ONLY because this call sits above it. Putting the call back below the return (the shape
# this PR's own header warns about) would leave every assertion above green, which is why the
# invariant is pinned here by line position rather than left to the reader of a comment.
# It must also come AFTER assert_queue_target: --start clears the OFF switch, so running it before
# the queue-target gate meant a start that then REFUSED had already un-stopped a deliberate --stop.
say_case "start revives the scheduled layer, from the right place in cmd_start (#1864)"
START_BODY="$(sed -n '/^cmd_start()/,/^}/p' "$SUP")"
[ -n "$START_BODY" ] && ok "cmd_start was found in the supervisor" \
  || bad "could not locate cmd_start in $SUP — this case would otherwise pass vacuously"
# Line numbers WITHIN cmd_start's own body, so nothing outside the function can satisfy them.
sched_ln="$(printf '%s\n' "$START_BODY" | grep -n '^  scheduler_ensure$' | head -1 | cut -d: -f1)"
return_ln="$(printf '%s\n' "$START_BODY" | grep -n 'if tmux has-session -t "\$SESSION"' | head -1 | cut -d: -f1)"
queue_ln="$(printf '%s\n' "$START_BODY" | grep -n '^  assert_queue_target$' | head -1 | cut -d: -f1)"
[ -n "$sched_ln" ] && ok "start calls scheduler_ensure" \
  || bad "cmd_start never calls scheduler_ensure — nothing revives the schedule on a running cell"
[ -n "$return_ln" ] && ok "the already-running early return is still in cmd_start" \
  || bad "the early return this case is about is gone from cmd_start — re-derive this assertion"
# ⛔ ITS OWN PRESENCE GUARD, like the other two. Without it a cmd_start that no longer contains
# `assert_queue_target` made the ordering block below skip BOTH its ok and its bad — no assertion
# ran, and the case still reported success. A gate whose anchor can vanish silently is not a gate.
[ -n "$queue_ln" ] && ok "cmd_start still gates on the queue target before it starts anything" \
  || bad "assert_queue_target is gone from cmd_start — the ordering assertion below would skip vacuously"
if [ -n "$sched_ln" ] && [ -n "$return_ln" ]; then
  [ "$sched_ln" -lt "$return_ln" ] \
    && ok "scheduler_ensure runs BEFORE the already-running early return (a dead loop is revived by start)" \
    || bad "scheduler_ensure is BELOW the already-running early return (line $sched_ln vs $return_ln) — a cell whose loop died while the controller lived would stay dead"
fi
if [ -n "$sched_ln" ] && [ -n "$queue_ln" ]; then
  [ "$queue_ln" -lt "$sched_ln" ] \
    && ok "scheduler_ensure runs AFTER assert_queue_target (a refused start cannot un-stop the schedule)" \
    || bad "scheduler_ensure runs BEFORE assert_queue_target (line $sched_ln vs $queue_ln) — a start that then refuses would already have cleared a deliberate --stop"
fi


# ── (zz) A CELL CAN RECOVER FROM ITS OWN LEFTOVERS — AND ONLY ITS OWN (agent-infra#2315) ─────────
# Measured 2026-10-28 on pi-cell-3 and pi-cell-4: ~12h where `systemctl is-active` said `active` and
# nothing cycled. Two leftovers had no recovery: a doctor session from a state dir that no longer
# exists, and a controller of THIS cell's state dir leaked from another harness root.
# ⛔ WHAT THESE LEGS MUST PROVE IS THE *SCOPE*, NOT THE AMBITION. An earlier revision of this change
# matched "mentions orch-loop.sh AND carries O=ours", which is ALSO true of the sanctioned controller:
# it would have killed the process `foreground_handover` exists to wait for, and the suite passed,
# because no arm asserted that a sanctioned controller SURVIVES. Leg (3) is that arm.
# ⛔ The decision half is portable on purpose: `_pid_is_foreign_root_leak` reads O through
# `_controller_env_state_dir`, which the legs below override. That is what lets the CONJUNCTION be
# tested on macOS, where /proc does not exist — instead of the whole matter skipping green.
say_case "a cell recovers from its OWN leftovers — and never touches the sanctioned controller or a peer (#2315)"
C="$T/own-guard"; mkdir -p "$C/o" "$C/h" "$C/bin" "$C/gone" "$C/peer"
export C SUP
fn() { sed -n "/^$1()/,/^}/p" "$SUP"; }
{
  echo 'log_line() { printf "%s\n" "$*"; }'
  for f in _proc_root _scan_controller_paths _controller_env_state_dir _pid_is_foreign_root_leak \
           _reap_still_leak cell_own_foreign_root_pids reap_own_foreign_root_leaks \
           _session_pane_state_dir doctor_session_state_dir session_names_own_state_dir \
           doctor_session_foreign doctor_session_orphaned_foreign; do fn "$f"; done
} > "$C/lib.sh"
# The conjunction legs (2)-(5) need the /proc read replaced: $FAKE_O is what it would say. The
# COLLECTION legs (8)-(9) need the REAL reader — they supply a fake proc root — so they source
# `lib2.sh`, which is the same set WITHOUT this override. Sharing one lib made legs 8-9 read an empty
# O and report "the collection selected nothing", which is how a fixture can look like a code defect.
cp "$C/lib.sh" "$C/lib2.sh"
cat >> "$C/lib.sh" <<'SH'
_controller_env_state_dir() { printf '%s\n' "${FAKE_O:-}"; }
SH
# ⛔ THE OWNERSHIP TERM'S SEAM (#2315 review P0) — appended to BOTH libs, because the term lives in
# `_pid_is_foreign_root_leak`, which legs (2)-(5) drive through `lib.sh` AND legs (8)-(13) drive through
# `lib2.sh`. The real `lock_controller_pid` reads `$LOCK`, `kill -0`, `ps -o command=` and `ps -o etime=`
# — i.e. the HOST's process table — so a fixture pid cannot mean what it says through it. This seam is
# the same shape as the `_controller_env_state_dir` override above: the stub answers the ownership
# question, and `_pid_is_foreign_root_leak`'s DECISION is what every leg grades. It is NOT inert:
# with $FAKE_OWNER = the candidate's pid the leg must report SAFE, and with the ownership term deleted
# from the shipped script that same leg reports LEAK and fails — so the call itself is pinned.
# ⛔ NOT A `for … in "$C/lib.sh" "$C/lib2.sh"` LOOP (#2315). The fixture-parity guard below
# ("the fixture's worker seed must not drift") flags ANY non-comment `for … in` line naming two or more
# `*.sh` literals, because that is the signature of a hand-written WORKER seed list — which is exactly
# how a new worker went missing in 52 unrelated failures. A loop over two lib PATHS trips it, and the
# guard is right to be blunt: the allow-list form was already proven dodgeable. So the stub is written
# twice, explicitly, through a helper whose `cat` is the same one the single-lib seam above uses.
_zz_ownership_stub() { # <lib>
  cat >> "$1" <<'SH'
lock_controller_pid() { printf '%s\n' "${FAKE_OWNER:-}"; }
SH
}
_zz_ownership_stub "$C/lib.sh"
_zz_ownership_stub "$C/lib2.sh"

# (0) PRECONDITION — every function this section drives must EXIST in $SUP. Legs (2)/(2b)/(4) assert
#     "SAFE", which is exactly what a MISSING function prints, so without this arm the whole negative
#     half of the contract passes over an implementation that was renamed or deleted (and a run against
#     the pre-#2315 script reports green for the arms that matter most).
_zz_missing=""
for f in _proc_root _scan_controller_paths _controller_env_state_dir _pid_is_foreign_root_leak \
         _reap_still_leak cell_own_foreign_root_pids reap_own_foreign_root_leaks \
         _session_pane_state_dir doctor_session_state_dir session_names_own_state_dir \
         doctor_session_foreign doctor_session_orphaned_foreign; do
  fn "$f" | grep -q "^$f()" || _zz_missing="$_zz_missing $f"
done
[ -z "$_zz_missing" ] \
  && ok "every function this section drives exists in the shipped supervisor (the negative arms below cannot pass over nothing)" \
  || bad "MISSING from the supervisor under test:${_zz_missing} — the 'SAFE'/'refused' arms would pass vacuously"

# (1) SHAPE — a shell whose command STRING merely mentions the path is not a controller
out="$(printf '%s\n' "4242 bash -c 'vim /x/orch-loop.sh'" "4243 bash /x/orch-loop.sh" | bash -c '. "$C/lib.sh"; _scan_controller_paths')"
case "$out" in
  "4243 /x/orch-loop.sh") ok "only the controller SHAPE (argv is <shell> <path>) is a candidate — a command string that mentions the path is not (#2315)" ;;
  *) bad "shape rule wrong — got [$out]" ;;
esac

# (2) THE NEGATIVE ARM — the sanctioned controller must NEVER be reaped (this is the P0-1 defect)
O="$C/o"; H="$C/h"
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o" bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 1 "'"$C"'/o/orch-loop.sh" "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  SAFE) ok "the SANCTIONED controller (\$O/orch-loop.sh carrying O=\$O) is NOT a reap candidate (#2315 P0-1)" ;;
  *) bad "the reap would kill the cell's OWN controller — the P0-1 defect is back: [$out]" ;;
esac
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o" bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 2 "'"$C"'/h/orch-loop.sh" "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  SAFE) ok "the HARNESS-root controller (\$HARNESS/orch-loop.sh) is NOT a reap candidate (#2315)" ;;
  *) bad "the reap would kill the harness controller: [$out]" ;;
esac

# (2b) THE DEPLOYED LAYOUT: the controller lives at <harness>/scripts/orchestrator-harness/orch-loop.sh,
# not <harness>/orch-loop.sh. An equality test against the shallow shape excludes nothing and selects
# the cell's own controller — measured live on pi-cell-4. This leg pins the nesting.
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o" bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 21 "'"$C"'/h/scripts/orchestrator-harness/orch-loop.sh" "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  SAFE) ok "a controller NESTED under the harness root (\$HARNESS/scripts/orchestrator-harness/…) is NOT a candidate — the deployed layout" ;;
  *) bad "the deployed nesting evaded the root exclusion — the cell's own controller would be reaped: [$out]" ;;
esac

# (3) a leak IS found: foreign root + our state dir in the environment
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o" bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 3 /tmp/harness-refresh.x/s2/pinroot/abc/orch-loop.sh "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  LEAK) ok "a controller from ANOTHER root serving THIS state dir IS a candidate (the leak #2095 generates)" ;;
  *) bad "a genuine foreign-root leak was not selected: [$out]" ;;
esac

# (4) PEER SAFETY — foreign root, but the environment names a DIFFERENT state dir
out="$(O="$O" HARNESS="$H" FAKE_O="$C/peer/o" bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 4 /tmp/other/orch-loop.sh "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  SAFE) ok "a PEER state dir's controller is never a candidate (#1761 — the property an over-broad match destroys)" ;;
  *) bad "the reap selected a PEER cell's controller: [$out]" ;;
esac

# (5) trailing slash on either side must not silently disable the (safe) match
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o/" bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 5 /tmp/other/orch-loop.sh "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  LEAK) ok "a trailing slash in O= does not defeat the match (normalised both sides)" ;;
  *) bad "a trailing slash turned a real leak into a silent no-op" ;;
esac

# (6) the doctor parse against a VERBATIM rendered command (REPO=/HARNESS_REPO= present — the P0-2
#     shape: their tails end in O='. An unanchored parse extracts `premise-labs/agent-infra` from it.)
mkdir -p "$C/live"
cat > "$C/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in
  list-panes) cat "$C/pane.txt" ; exit 0 ;;
  kill-session) printf '%s\n' "\$2" >> "$C/killed.log"; exit 0 ;;
esac
exit 1
SH
chmod +x "$C/bin/tmux"
# ⛔ THE FIXTURE IS THE DEPLOYED STRING, IN THE DEPLOYED ORDER — `O='…'` comes BEFORE
# `HARNESS_REPO='…'` in the real command (see the rendered doctor string in `start_doctor_loop`).
# An earlier fixture put O LAST, and greedy `.*O='` then picked the right value BY ACCIDENT: the leg
# went green on the P0-2 defect and proved nothing. Order is the whole test.
printf "%s\n" "set -a; [ ! -f '/home/cmux/cell-home/.pi/keys.env' ] || . '/home/cmux/cell-home/.pi/keys.env'; set +a; export ORCH_FOREGROUND=0; unset GH_REPO; HOME='/home/cmux/cell-home' CELL_HOME='/home/cmux/cell-home' O='$C/live' REPO='daniel-ospina/agent-infra' OR='daniel-ospina/agent-infra' SESSION='orch' SCOPE='auto' ENV_FILE='/home/cmux/cell-home/.pi/keys.env' DOCTOR_SESSION='cell-doctor' HARNESS_REPO='premise-labs/agent-infra' HARNESS_REF='main' MIN_FREE_MB='8192' bash '/home/cmux/harness/scripts/orchestrator-harness/cloud-cell-doctor.sh' loop 2>&1 | tee -a '$C/live/logs/cell-doctor.log'" > "$C/pane.txt"
mkdir -p "$C/live/logs"
out="$(PATH="$C/bin:$PATH" O="$C/o" DOCTOR_SESSION=cell-doctor bash -c '. "$C/lib.sh"; doctor_session_state_dir || echo PARSE-FAILED; doctor_session_foreign && echo FOREIGN; doctor_session_orphaned_foreign && echo ORPHAN-ACCEPTED || echo REFUSED')"
# ⛔ THE PARSE IS ASSERTED, NOT JUST THE DECISION (found by extraction while landing this change).
# `REFUSED` alone is what a MISSING `doctor_session_state_dir` also produces — the leg went green over a
# helper that no longer existed. Naming the value the parse must extract is what makes this arm
# sensitive to the P0-2 defect AND to its own fixture: `premise-labs/agent-infra` here means the greedy
# match won.
case "$out" in
  "$C/live"*) ok "the anchored parse extracts the REAL \$O from a rendered command that also carries REPO=/HARNESS_REPO= (a bare REFUSED would pass over a missing helper)" ;;
  *) bad "the doctor parse did not yield the live state dir (got [$(printf '%s' "$out" | tr '\n' '/')]) — the P0-2 greedy match may have won" ;;
esac
case "$out" in
  *FOREIGN*REFUSED*) ok "a doctor session from a LIVE state dir is refused even with REPO=/HARNESS_REPO= in the string (the P0-2 greedy-parse defect)" ;;
  *) bad "the doctor parse mis-read the rendered command — a live peer's session could be killed: [$out]" ;;
esac
[ -f "$C/killed.log" ] && bad "a peer's doctor session was KILLED (killed.log exists) — #1761 violation" \
                       || ok "no peer doctor session was killed (killed.log is empty by absence)"

# (7) and a session naming a state dir that no longer exists IS recoverable
# (7) and a session naming a state dir that no longer exists IS recoverable. Same deployed ORDER
#     (`O='…'` first): with an unanchored parse this one extracts the HARNESS_REPO tail, which is not an
#     absolute path, so the orphan branch can never fire on a real rendered command.
printf "%s\n" "set -a; [ ! -f '/home/cmux/cell-home/.pi/keys.env' ] || . '/home/cmux/cell-home/.pi/keys.env'; set +a; export ORCH_FOREGROUND=0; unset GH_REPO; HOME='/home/cmux/cell-home' CELL_HOME='/home/cmux/cell-home' O='$C/gone/o' REPO='daniel-ospina/agent-infra' OR='daniel-ospina/agent-infra' SESSION='orch' SCOPE='auto' ENV_FILE='/home/cmux/cell-home/.pi/keys.env' DOCTOR_SESSION='cell-doctor' HARNESS_REPO='premise-labs/agent-infra' HARNESS_REF='main' MIN_FREE_MB='8192' bash '/home/cmux/harness/scripts/orchestrator-harness/cloud-cell-doctor.sh' loop 2>&1 | tee -a '$C/gone/o/logs/cell-doctor.log'" > "$C/pane.txt"
out="$(PATH="$C/bin:$PATH" O="$C/o" DOCTOR_SESSION=cell-doctor bash -c '. "$C/lib.sh"; doctor_session_foreign && echo FOREIGN; doctor_session_orphaned_foreign || echo REFUSED')"
case "$out" in
  *FOREIGN*"$C/gone/o"*) ok "a doctor session naming a VANISHED state dir is identified as recoverable (#2315)" ;;
  *) bad "a vanished state dir's doctor session was not identified — got [$out]" ;;
esac

# (8) THE COLLECTION PATH, EXERCISED END TO END WITH A FAKE PROC ROOT + A STUBBED `ps`.
# Without PROC_ROOT this leg cannot exist on a Mac, and the function that decides LIFE OR DEATH for a
# running controller would ship with its happy path untested. The table below is the measured shape of
# the incident: the sanctioned controller, a real leak (foreign root, OUR state dir), and a peer's
# controller (foreign root, THEIR state dir) — all three alive at once.
PR="$C/proc"; mkdir -p "$PR/101" "$PR/202" "$PR/303" "$C/bin2"
printf 'O=%s\0' "$O"      > "$PR/101/environ"   # sanctioned controller
printf 'O=%s\0' "$O"      > "$PR/202/environ"   # leak: foreign root, our state dir
printf 'O=%s\0' "$C/peer/o" > "$PR/303/environ" # peer: foreign root, their state dir
cat > "$C/bin2/ps" <<SH
#!/bin/bash
case "\$*" in
  *"-eo pid=,command="*)
    echo "101 bash $O/orch-loop.sh"
    echo "202 bash /tmp/harness-refresh.zz/s2/pinroot/abc/orch-loop.sh"
    echo "303 bash /tmp/other-cell/orch-loop.sh"
    echo "404 sh -c vim /tmp/somewhere/orch-loop.sh"   # a STRING that mentions the path, not a controller
    exit 0 ;;
  *"-o pid=,command= -p 202"*) echo "202 bash /tmp/harness-refresh.zz/s2/pinroot/abc/orch-loop.sh"; exit 0 ;;
  *"-o command= -p 202"*) echo "bash /tmp/harness-refresh.zz/s2/pinroot/abc/orch-loop.sh"; exit 0 ;;
  *"-p 101"*) echo "101 bash $O/orch-loop.sh"; exit 0 ;;
  *"-p 303"*) echo "303 bash /tmp/other-cell/orch-loop.sh"; exit 0 ;;
esac
exit 0
SH
chmod +x "$C/bin2/ps"
# ⛔ `kill` IS A BASH BUILTIN, SO STUBBING `ps` ALONE DID NOT CONTAIN THE SIGNAL (review P1). The reap
# runs `kill -TERM 202` / `kill -KILL 202`, and only `ps` was in `$C/bin2` — so a suite that is explicitly
# designed to run on a macOS laptop (legs 0/8/10 exist for exactly that) sent a REAL signal to PID 202 of
# whichever machine ran it, and to 202 again with -KILL if it survived. Two defects in one: a test that can
# shoot an unrelated process, and a leg that could not discriminate — it asserted the AUDIT LINE, which the
# reap prints BEFORE it signals, so deleting the entire kill loop left the leg green. The stub below records
# every signal to $KILL_LOG and makes the pid report dead once signalled (so the grace loop terminates
# deterministically instead of sleeping out the bound); leg (9) then asserts the EXACT signal set.
cat >> "$C/lib2.sh" <<'SH'
kill() {
  local l="${KILL_LOG:-$C/kills-unset}"
  case "${1:-}" in
    -0) [ ! -f "$l.dead.${2:-}" ] ;;
    *) printf '%s %s\n' "${1:-}" "${2:-}" >> "$l"; : > "$l.dead.${2:-}" ;;
  esac
}
SH
out="$(PATH="$C/bin2:$PATH" PROC_ROOT="$PR" O="$O" HARNESS="$H" bash -c '. "$C/lib2.sh"; cell_own_foreign_root_pids "$O" "$HARNESS"')"
case "$out" in
  202) ok "the COLLECTION path selects exactly the real leak — not the sanctioned controller (101), not the peer (303), not a command STRING (404)" ;;
  *) bad "collection selected the wrong set — expected [202], got [$out]" ;;
esac

# (9) and the reap actually signals it, with the audit line naming only that pid
rm -f "$C/kills9" "$C/kills9.dead."*
reaped="$(KILL_LOG="$C/kills9" PATH="$C/bin2:$PATH" PROC_ROOT="$PR" O="$O" HARNESS="$H" bash -c '. "$C/lib2.sh"; reap_own_foreign_root_leaks "$O" 1; echo "RC=$?"')"
case "$reaped" in
  *"pid 202"*) ok "the reap names the leak it is about to signal (auditable: which pid, which state dir)" ;;
  *) bad "the reap did not name the pid it acted on — got [$(printf '%s' "$reaped" | tr '\n' ' ')]" ;;
esac
case "$reaped" in
  *"RC=2"*) bad "the reap reported CANNOT-DETERMINE on a readable table (rc 2)" ;;
  *) : ;;
esac
# ⛔ THE SIGNAL IS THE ASSERTION, NOT THE ANNOUNCEMENT (review P1). The reap prints its audit line BEFORE
# the loop, so an arm that reads only that line passes with the loop deleted — measured by mutating the
# `kill -TERM` out of the shipped script. What is pinned here is the EXACT signal set: TERM to the one
# real leak, and to nothing else in a table that also holds the sanctioned controller (101), a peer (303)
# and a command STRING (404). RED on revert: the loop deleted -> empty log; a scope widened to the
# sanctioned controller or the peer -> an extra line.
_zz_signals="$(printf '%s' "$(cat "$C/kills9" 2>/dev/null)" | tr '\n' ';' | sed 's/;$//')"
case "$_zz_signals" in
  '-TERM 202') ok "the reap SIGNALS exactly the one real leak — TERM 202, and no signal to the sanctioned controller (101), the peer (303) or a command string (404)" ;;
  '') bad "the reap issued NO signal at all — the audit line is not the reap (the kill loop is missing or unreachable)" ;;
  *) bad "the reap signalled the wrong set — expected [-TERM 202], got [$_zz_signals]" ;;
esac

# (9b) ⛔ CANNOT-MEASURE IS FAIL-CLOSED (#2315). A `ps` that fails returns the SAME empty answer a
# genuinely leak-free box returns — which is why the collector captures the table first and treats a
# failed read as CANNOT DETERMINE. Without that split this leg's box reports "reaped: no controller from
# another harness root serves … any more": a broken cell reading as a clean one.
mkdir -p "$C/bin3"
cat > "$C/bin3/ps" <<'SH'
#!/bin/bash
exit 1
SH
chmod +x "$C/bin3/ps"
out="$(PATH="$C/bin3:$PATH" PROC_ROOT="$PR" O="$O" HARNESS="$H" bash -c '. "$C/lib2.sh"; cell_own_foreign_root_pids "$O" "$HARNESS" || echo COLLECT-NOT-DETERMINED; reap_own_foreign_root_leaks "$O" 1; echo "RC=$?"')"
case "$out" in
  *COLLECT-NOT-DETERMINED*"RC=2"*) ok "an UNREADABLE process table is CANNOT-DETERMINE (collector rc 1, reap rc 2), never a clean sweep" ;;
  *) bad "a failed \`ps\` was reported as an answer — got [$(printf '%s' "$out" | tr '\n' ' ')]" ;;
esac
case "$out" in
  *"reaped:"*) bad "the reap printed its PASS line over a table it could not read: [$(printf '%s' "$out" | tr '\n' ' ')]" ;;
  *) ok "the reap never prints its 'reaped: no controller …' pass line when it could not measure" ;;
esac

# (10) where /proc is absent the collector cannot answer, and the reap SAYS SO instead of reporting a
#      clean sweep. The absence is simulated through PROC_ROOT (the seam's whole purpose) so this leg
#      runs identically on a Linux cell and on a Mac — a host-gated skip would leave the macOS case
#      unpinned, and "skipped green" is how the /proc half of a safety rule rots.
out="$(PATH="$C/bin2:$PATH" PROC_ROOT="$C/noproc-absent" O="$O" HARNESS="$H" bash -c '. "$C/lib2.sh"; cell_own_foreign_root_pids "$O" "$HARNESS" || echo COLLECT-NOT-DETERMINED; reap_own_foreign_root_leaks "$O" 1; echo "RC=$?"')"
case "$out" in
  *COLLECT-NOT-DETERMINED*"cannot determine"*"RC=2"*) ok "without /proc the collector cannot answer and the reap returns CANNOT-DETERMINE (rc 2) out loud — never a blind kill" ;;
  *) bad "the reap did not fail closed without /proc: [$(printf '%s' "$out" | tr '\n' ' ')]" ;;
esac
case "$out" in
  *"reaped:"*) bad "without /proc the reap claimed a clean sweep it never performed" ;;
  *) : ;;
esac

# (10b) ⛔ THE OWNERSHIP TERM (#2315 review P0). A controller that holds THIS state dir's lock is this
#       cell's controller WHATEVER TREE IT EXECUTES — and a live one routinely executes an OLDER pin tree:
#       `harness-refresh` reports `restart-pending` precisely because "the running controller still
#       executes an older tree", and `HARNESS_PIN_DIR/<sha12>` pins are per-commit with the previous
#       one surviving until `prune`. That process satisfies SHAPE + ROOT (it is outside the CURRENT
#       `$HARNESS`) + CELL (`O=` ours), so before this term it was selected for `kill -TERM` -> `kill
#       -KILL` — and `foreground_handover`'s pre-loop reap did it to the very controller its wait loop
#       exists to wait for, which is `CONTROLLER_HANDOVER_TIMEOUT` (3600 s) of handover replaced by 10 s
#       of killing in-flight landing work. The path below is the DEPLOYED nesting under an OLD pin, not
#       a shallow fixture, because the previous fixture shape is what hid the ROOT defect.
OLDPIN="/tmp/oldpin.zz/a1b2c3d4e5f6/scripts/orchestrator-harness/orch-loop.sh"
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o" FAKE_OWNER=202 bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 202 '"$OLDPIN"' "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  SAFE) ok "the LOCK OWNER running an OLDER pin tree is NOT a leak — the controller a handover waits for is never reaped (review P0)" ;;
  *) bad "a controller holding this state dir's lock was classified as a LEAK — a service-mode upgrade would SIGTERM/SIGKILL the controller it is waiting for: [$out]" ;;
esac
# ⛔ AND THE TERM IS OWNERSHIP, NOT "ANY PIN-SHAPED PATH". The pin root is deliberately NOT a term: the
# #2095 leak this whole change exists for lives at exactly `<pinroot>/<sha>/…` (see the 202 fixture), so
# excluding pin-shaped trees would exclude the leak and restore the 12 h dead cell. The SAME old-pin
# process, when nothing owns it, stays a candidate — that is the arm that keeps the ownership exclusion
# from silently becoming a pin-directory exclusion.
out="$(O="$O" HARNESS="$H" FAKE_O="$C/o" FAKE_OWNER= bash -c '. "$C/lib.sh"; _pid_is_foreign_root_leak 202 '"$OLDPIN"' "$O" "$HARNESS" && echo LEAK || echo SAFE')"
case "$out" in
  LEAK) ok "…and the SAME old-pin controller is a candidate when nothing owns it — the exclusion is OWNERSHIP, not a pin-directory guess (the #2095 leak is pin-shaped)" ;;
  *) bad "the ownership term widened into a pin-root exclusion — an UNOWNED leaked controller under a pin root would never be reaped, which is the 12 h dead cell #2315 exists to end: [$out]" ;;
esac
# (10c) …and the REAP cannot reach it either. The term is graded above, but the hazard is the verb, so it
#       is driven end to end: the same table that selects 202 for the unowned case must select NOTHING,
#       and issue NO signal, when 202 holds the lock.
rm -f "$C/kills-owned" "$C/kills-owned.dead."*
out="$(KILL_LOG="$C/kills-owned" PATH="$C/bin2:$PATH" PROC_ROOT="$PR" O="$O" HARNESS="$H" FAKE_OWNER=202 bash -c '. "$C/lib2.sh"; cell_own_foreign_root_pids "$O" "$HARNESS"; reap_own_foreign_root_leaks "$O" 1; echo "RC=$?"')"
_zz_own_kills="$(cat "$C/kills-owned" 2>/dev/null)"
case "$out:$_zz_own_kills" in
  *"RC=0"*:) ok "the REAP of an owned controller is a no-op with NO signal — the handover's controller is never TERMed or KILLed (review P0)" ;;
  *) bad "the reap reached the lock owner — output [$out], signals [$_zz_own_kills]" ;;
esac
# (10d) ⛔ `foreground_handover` MUST READ OWNERSHIP BEFORE IT REAPS (#2315 review P0). The ownership term
#       closes the hazard per candidate; this pin closes it per CALL, so the ordering itself is asserted
#       rather than left to the reader. A reap hoisted back above the `_own` read restores the exact
#       defect — 3600 s of handover replaced by a 10 s kill — and every other leg above stays green.
#       ⛔ THE EXTRACTION MUST TOLERATE THE NESTING: `foreground_handover` is a function defined INSIDE
#       `cmd_start`, so it is INDENTED ("  foreground_handover() {") and it closes with an indented `}`.
#       The first version matched `^foreground_handover()` and found NOTHING, then reported three `bad`s
#       against an empty string — a false pin that a reader would have taken for three code defects.
say_case 'the handover reads OWNERSHIP before it reaps (#2315 review P0)'
_zz_fh="$(sed -n '/^[[:space:]]*foreground_handover()/,/^[[:space:]]*}$/p' "$SUP")"
[ -n "$_zz_fh" ] && ok 'foreground_handover was found in the supervisor' \
                 || bad 'could not locate foreground_handover in the supervisor — this case would otherwise pass vacuously'
_zz_own_ln="$(printf '%s\n' "$_zz_fh" | grep -n '^    _own="\$(owned_controller_pids' | head -1 | cut -d: -f1)"
_zz_reap_ln="$(printf '%s\n' "$_zz_fh" | grep -n 'reap_own_foreign_root_leaks "\$O"' | head -1 | cut -d: -f1)"
[ -n "$_zz_own_ln" ] && ok 'the handover reads the owned set explicitly before its pre-loop reap' \
                     || bad 'the pre-loop `_own` read is gone from foreground_handover — re-derive this pin'
[ -n "$_zz_reap_ln" ] && ok 'the pre-loop reap is still present (the case #2315 fixes is not dropped)' \
                      || bad 'the pre-loop reap is gone from foreground_handover — a dead cell would no longer be recoverable by start'
if [ -n "$_zz_own_ln" ] && [ -n "$_zz_reap_ln" ]; then
  [ "$_zz_own_ln" -lt "$_zz_reap_ln" ] \
    && ok 'the pre-loop reap runs AFTER the ownership read — a live owned controller is never reaped by the handover' \
    || bad "the pre-loop reap runs BEFORE the ownership read (line $_zz_reap_ln vs $_zz_own_ln) — a service-mode upgrade would kill the controller CONTROLLER_HANDOVER_TIMEOUT exists to wait for"
fi

# (11) THE ISSUE'S TITLE, END TO END: a killed controller's leftover SESSION is cleared by `stop`
#      when — and only when — its own pane command names THIS state dir. This is ask (a) as written:
#      "stop may clear a session it can prove belongs to this state dir by shape (no lock, no
#      controller)". Driven against the SHIPPED script (not the extracted functions): the decision
#      lives in cmd_stop's refusal path, and a re-implementation of it would pass on the broken copy.
C2="$T/own-session"; mkdir -p "$C2/bin" "$C2/o" "$C2/home"
# ⛔ `REPO` HERE IS `$C2/home`, SO IT NEEDS AN ORIGIN TOO (#2093). `stop`'s queue pre-flight reads it,
# and a checkout with no origin is a state the verb refuses — which would turn every #2315 arm below
# into a red on the gate rather than on the leftover sweep it pins. See `cell_repo` in §2402.
cell_repo "$C2/home" daniel-ospina/agent-infra || bad "fixture: could not give the own-session checkout an origin"
: > "$C2/home/keys.env"
# The tmux double is STATEFUL: a session exists while $C2/session does, and kill-session removes it —
# so "did stop clear it" is answered by the next has-session, exactly as the real verb reads it.
cat > "$C2/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in
  has-session) [ -f "$C2/session" ] && exit 0 || exit 1 ;;
  list-panes)   [ -f "$C2/session" ] && cat "$C2/pane.txt" || exit 1 ;;
  kill-session) printf '%s\n' "\$*" >> "$C2/killed"; rm -f "$C2/session"; exit 0 ;;
  ls)           [ -f "$C2/session" ] && echo orch || true ; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$C2/bin/tmux"
# A process table with nothing of ours in it: this is the state a killed controller leaves behind. It
# must be NON-EMPTY — an empty answer is what `owned_controller_pids`/`seen_controller_pids` read as
# "the table could not be read" (their own rc-1 rule), and that refusal is a different arm.
cat > "$C2/bin/ps" <<'SH'
#!/bin/bash
echo "1 0 /sbin/launchd"
exit 0
SH
chmod +x "$C2/bin/ps"
render_leftover_pane() { # <state-dir>; the DEPLOYED order, O= first
  printf '%s\n' "set -a; [ ! -f '$C2/home/keys.env' ] || . '$C2/home/keys.env'; set +a; unset GH_REPO; PATH='$1/gh-limit':\"\$PATH\" HOME='$C2/home' CELL_HOME='$C2/home' REPO='daniel-ospina/agent-infra' O='$1' OR='daniel-ospina/agent-infra' SCOPE='auto' HARNESS_REPO='premise-labs/agent-infra' HARNESS_REF='main' bash '$1/orch-loop.sh' 2>&1 | tee -a '$1/logs/controller.log'" > "$C2/pane.txt"
}
run_stop() { # <state-dir>; runs the SHIPPED stop, returns its rc in S_RC, output in S_OUT
  # ⛔ `S_PROC` LETS A LEG SAY WHAT THE REAP CAN SEE (#2315 review P1). Without it the reap's verdict
  # depended on the HOST — `/proc` exists on a Linux cell and is absent on a Mac — so the same leg
  # asserted "lock released" on one platform and, after the reap's rc was made load-bearing, would
  # assert the opposite on the other. A leg that grades a platform is not a pin.
  S_RC=0; S_OUT="$(PATH="$C2/bin:$PATH" PROC_ROOT="${S_PROC:-}" CELL_HOME="$C2/home" ENV_FILE="$C2/home/keys.env" \
    SESSION=orch O="$1" REPO="$C2/home" OR=daniel-ospina/agent-infra SCOPE=own \
    HARNESS="$C2/harness" bash "$SUP" stop 2>&1)" || S_RC=$?
}
: > "$C2/session"; : > "$C2/killed"; render_leftover_pane "$C2/o"
# A proc root the reap CAN read, holding no candidate: this is a cell whose sweep is provable, so the
# leftover path is allowed to release the lock (the assertion this leg has always made).
mkdir -p "$C2/proc-clean"
S_PROC="$C2/proc-clean"
# The killed controller left a lock naming a DEAD pid (a kill/OOM/reboot does). The leftover path must
# reach `stop`'s shared tail, which is what releases it — an early return there would leave the next
# `start` to `acq()` a lock whose recycled pid makes it exit 0 silently, dispatching nothing.
printf '999999\n' > "$C2/o/.orch.lock"
run_stop "$C2/o"
case "$S_RC:$([ -f "$C2/session" ] && echo SESSION-LEFT || echo SESSION-GONE)" in
  0:SESSION-GONE) ok "stop CLEARS a leftover session whose own pane command names THIS state dir — the measured 'neither start nor stop can clear' case (#2315 ask a)" ;;
  *) bad "stop did not clear this state dir's own leftover session (rc=$S_RC, $(cat "$C2/killed" 2>/dev/null | tr '\n' ' ')) — out: [$(printf '%s' "$S_OUT" | tr '\n' ' ')]" ;;
esac
case "$S_OUT" in
  *"clearing this state dir's leftover"*) ok "…and SAYS it cleared a leftover rather than reporting a plain stop" ;;
  *) bad "the clear was silent about what it was: [$S_OUT]" ;;
esac
case "$([ -f "$C2/o/.orch.lock" ] && echo LOCK-LEFT || echo LOCK-GONE)" in
  LOCK-GONE) ok "…and the leftover path still reaches the shared tail, so the dead owner's lock is RELEASED (not left for the next start to trip on)" ;;
  *) bad "the stale .orch.lock survived a cleared leftover — the next start would acq() a dead pid's lock and exit 0" ;;
esac
# (12) THE PEER CASE — same shape, a DIFFERENT state dir in the pane command. This must still refuse:
#      the machine-scoped session name is not evidence, and killing a peer cell's session is the #1856
#      hazard this whole fence exists for.
: > "$C2/session"; : > "$C2/killed"; render_leftover_pane "$C2/peer-cell"
run_stop "$C2/o"
case "$S_RC:$([ -f "$C2/session" ] && echo SESSION-LEFT || echo SESSION-GONE)" in
  0:*) bad "stop reported SUCCESS over a session that is not this state dir's (rc=0) — #1856" ;;
  *:SESSION-GONE) bad "stop KILLED a peer state dir's session ($(cat "$C2/killed" | tr '\n' ' ')) — #1856" ;;
  *) ok "stop still REFUSES a session whose pane command names another state dir (peer cell: refused, not killed)" ;;
esac
case "$S_OUT" in
  *"does not name $C2/o"*) ok "…and the refusal names the evidence it lacked (the pane command does not name this state dir)" ;;
  *) bad "the refusal does not say what it could not prove: [$S_OUT]" ;;
esac
# (13) and an UNREADABLE pane is a refusal too — a tmux that cannot answer must never authorise a kill.
: > "$C2/session"; : > "$C2/killed"; : > "$C2/pane.txt"
run_stop "$C2/o"
case "$S_RC:$([ -f "$C2/session" ] && echo SESSION-LEFT || echo SESSION-GONE)" in
  0:*) bad "stop reported success over an unreadable session (rc=0)" ;;
  *:SESSION-GONE) bad "stop killed a session whose pane could not be read — fail-OPEN" ;;
  *) ok "an UNREADABLE pane refuses the clear (fail-closed: no evidence, no kill)" ;;
esac
# (14) AND `start` TAKES OVER: the service-mode handover (`ORCH_FOREGROUND=1`, what the systemd unit
#      runs) used to wait out an orphan session it could never end and then die naming a remedy `stop`
#      refused to perform — the "active forever, nothing cycles" shape the issue measured. With the
#      session provably ours it is cleared and the start proceeds to launch (the launch itself fails
#      here — there is no harness in the fixture — so the assertion is on the CLEARING, not on the
#      launch, and it is BOUNDED: a regression to an unbounded wait must redden this leg, not hang CI.
#      The bound is a watchdog process, not `timeout(1)` — that is GNU coreutils and absent on macOS,
#      where this suite must run (the whole section exists to run here).
run_bounded() { # <seconds> <cmd…>; kills the command at the bound, returns its rc
  local secs="$1" p w r; shift
  ( "$@" ) & p=$!
  ( sleep "$secs"; kill -9 "$p" 2>/dev/null ) & w=$!
  wait "$p"; r=$?
  kill "$w" 2>/dev/null || true
  return "$r"
}
: > "$C2/session"; : > "$C2/killed"; render_leftover_pane "$C2/o"
F_OUT="$(PATH="$C2/bin:$PATH" CELL_HOME="$C2/home" ENV_FILE="$C2/home/keys.env" \
  SESSION=orch O="$C2/o" REPO="$C2/home" OR=daniel-ospina/agent-infra SCOPE=own \
  HARNESS="$C2/harness" ORCH_FOREGROUND=1 CONTROLLER_ORPHAN_TIMEOUT=5 \
  run_bounded 60 bash "$SUP" start 2>&1)" || true
case "$F_OUT" in
  *"clearing this state dir's leftover"*) ok "service-mode start CLEARS this state dir's orphan session instead of waiting out a session nothing owns (#2315)" ;;
  *) bad "service-mode start did not clear this state dir's orphan session: [$(printf '%s' "$F_OUT" | tr '\n' ' ' | cut -c1-400)]" ;;
esac
case "$([ -f "$C2/session" ] && echo SESSION-LEFT || echo SESSION-GONE)" in
  SESSION-GONE) ok "…and the leftover session is actually GONE after the handover" ;;
  *) bad "the handover reported a clear but the session is still there" ;;
esac

# (11b) ⛔ THE CLEAR IS PROVABLE, THE SWEEP MAY NOT BE — AND THE LOCK RELEASE RESTS ON THE SWEEP
#       (#2315 review P1). `reap_own_foreign_root_leaks` returns 1 (a candidate SURVIVED TERM/KILL) or
#       2 (cannot determine: `/proc` absent — which is EVERY macOS visit — or the table unreadable), and
#       the only thing that is supposed to prove "no controller of this state dir is left" is that reap,
#       because the leak this change is about is invisible to both ownership reads by construction. A
#       lock released on an unproven sweep lets the next `start` `acq()` it and put a SECOND dispatcher
#       on the same queue (#1761), so the verb must fail and leave the lock. The lock is left naming a
#       DEAD pid, which `acq()` clears itself, so `stop; start` still recovers the cell.
: > "$C2/session"; : > "$C2/killed"; render_leftover_pane "$C2/o"
printf '999999\n' > "$C2/o/.orch.lock"
S_PROC="$C2/proc-absent"   # does not exist -> the reap cannot determine, on Linux AND on macOS
run_stop "$C2/o"
case "$S_RC:$([ -f "$C2/session" ] && echo SESSION-LEFT || echo SESSION-GONE)" in
  0:*) bad "stop reported a CLEAN stop (rc=0) after a reap that could not prove the cell clear — the lock was released over a controller it cannot see (#2315 review P1)" ;;
  *:SESSION-LEFT) bad "the leftover session survived a stop whose sweep was unprovable — the clear is independently provable and must still happen" ;;
  *) ok "stop FAILS (rc=$S_RC) when the reap cannot prove the cell clear, while still clearing the provable leftover session" ;;
esac
case "$([ -f "$C2/o/.orch.lock" ] && echo LOCK-LEFT || echo LOCK-GONE)" in
  LOCK-LEFT) ok "…and it does NOT release .orch.lock on an unproven sweep — a lock removed while a controller may still serve this queue is #1761's duplicate" ;;
  *) bad "the lock was RELEASED after a reap that could not prove the cell clear — the next start would acq() it beside a live leftover (#2315 review P1)" ;;
esac
case "$S_OUT" in
  *"could NOT be proven gone"*) ok "…and it SAYS which proof it lacked, instead of reporting a clean sweep it never reached" ;;
  *) bad "the refusal does not name the unproven sweep: [$S_OUT]" ;;
esac

# (14b) ⛔ AND THE OPERATOR PATH MUST NOT CALL A LEFTOVER "ALREADY RUNNING" (#2315 review P1). This is
#       the measured 12 h false green: the cell dispatched nothing, `start` printed
#       "already running (tmux session 'orch', no controller pid observed yet)" and exited 0. The reap
#       above cannot reach it (a leaked controller runs neither $O/orch-loop.sh nor the harness path,
#       so it was never in `seen0`). `start` must refuse — loudly, naming the leftover and the one
#       verb that clears it — and it must NOT kill the session: a concurrent `start` is
#       indistinguishable for the seconds before its controller `acq()`s, and shooting that is the
#       in-flight-landing-work death the handover's ownership guard exists to prevent.
: > "$C2/session"; : > "$C2/killed"; render_leftover_pane "$C2/o"
rm -f "$C2/o/.orch.lock"
# ⛔ THE OPERATOR PATH REACHES `assert_queue_target` FIRST (service mode does not), so the fixture's
# REPO must be a checkout whose `origin` names the queue this cell declares — otherwise `start` dies on
# the QUEUE check and never reaches the branch under test. The first draft of this leg reported
# "neither names the leftover nor the remedy" against a FATAL about `remote get-url origin`: the leg
# was asserting on the wrong refusal, which is a leg that grades nothing. `git` stays REAL (the suite's
# standing rule) — this is a real, empty repo with a real remote.
git -C "$C2/home" init -q 2>/dev/null || true
git -C "$C2/home" remote add origin https://github.com/daniel-ospina/agent-infra.git 2>/dev/null \
  || git -C "$C2/home" remote set-url origin https://github.com/daniel-ospina/agent-infra.git 2>/dev/null || true
N_OUT="$(PATH="$C2/bin:$PATH" PROC_ROOT="$C2/proc-clean" CELL_HOME="$C2/home" ENV_FILE="$C2/home/keys.env" \
  SESSION=orch O="$C2/o" REPO="$C2/home" OR=daniel-ospina/agent-infra SCOPE=own \
  HARNESS="$C2/harness" CONTROLLER_ORPHAN_TIMEOUT=5 \
  run_bounded 60 bash "$SUP" start 2>&1)"; N_RC=$?
[ "$N_RC" -ne 0 ] \
  && ok "start is NON-ZERO (rc=$N_RC) over this state dir's own leftover session — no more rc 0 over a cell that dispatches nothing" \
  || bad "start returned 0 over a provable leftover session — the 12 h false green is back (#2315 review P1)"
case "$N_OUT" in
  *"LEFTOVER"*"stop"*) ok "…and it NAMES the leftover and the verb that clears it, rather than reporting 'already running'" ;;
  *"already running"*) bad "start still answers 'already running' over a leftover it can prove is not one" ;;
  *) bad "the refusal neither names the leftover nor the remedy: [$(printf '%s' "$N_OUT" | tr '\n' ' ' | cut -c1-400)]" ;;
esac
case "$([ -f "$C2/session" ] && echo SESSION-LEFT || echo SESSION-GONE):$(cat "$C2/killed" 2>/dev/null)" in
  SESSION-LEFT:) ok "…and start did NOT kill the session — a concurrent start's session must never be shot (#2315 review P1)" ;;
  SESSION-GONE:*) bad "start killed the session ($(cat "$C2/killed" 2>/dev/null | tr '\n' ' ')) — a racing start is indistinguishable here and its landing work would die" ;;
  *) bad "start signalled something while refusing the leftover: [$(cat "$C2/killed" 2>/dev/null | tr '\n' ' ')]" ;;
esac

# (15) ⛔ THE ENVIRON READ MUST NOT FAIL OPEN ON A LARGE environ (#2315 review MEDIUM). `head -1` exits
#      early by design, so on an `environ` big enough to outlive a 64 KiB pipe buffer the producer takes
#      SIGPIPE and — under `set -o pipefail` — `_controller_env_state_dir` returns NON-ZERO having
#      printed the right value. `_pid_is_foreign_root_leak` reads non-zero as "not this state dir's",
#      so a REAL leak would be classified not-a-leak and never reaped — a fail-OPEN in the direction of
#      the 12 h dead cell. `/proc/<pid>/environ` is exactly a file that can carry a large environment,
#      and the O= term is the one that makes the reap scope-safe, so this is the load-bearing half.
BIG="$C/proc-big"; mkdir -p "$BIG/4242" "$C/bin3"
{ printf 'O=%s\0' "$O"; printf 'PAD=%s\0' "$(printf '%*s' 200000 '')"; } > "$BIG/4242/environ"
cat > "$C/bin3/ps" <<SH
#!/bin/bash
case "\$*" in
  *"-eo pid=,command="*) echo "4242 bash /tmp/harness-refresh.zz/s2/pinroot/abc/orch-loop.sh"; exit 0 ;;
  *"-p 4242"*) echo "4242 bash /tmp/harness-refresh.zz/s2/pinroot/abc/orch-loop.sh"; exit 0 ;;
esac
exit 0
SH
chmod +x "$C/bin3/ps"
out="$(PATH="$C/bin3:$PATH" PROC_ROOT="$BIG" O="$O" HARNESS="$H" bash -c '. "$C/lib2.sh"; cell_own_foreign_root_pids "$O" "$HARNESS"')"
case "$out" in
  4242) ok "a >64 KiB environ still yields the O= this state dir owns — the foreign-root leak is SELECTED, so the read cannot fail open on a big environment (review MEDIUM)" ;;
  *) bad "the O= read failed on a large environ (got [$out]) — a real leaked controller would be classified not-a-leak and never reaped: the SIGPIPE/pipefail fail-open (#2315 review MEDIUM)" ;;
esac

# ══ #2039 — the gh REST ADAPTER reaches $O on a CELL, and it is FIRST on the controller's PATH ══
say_case "the cell seeds the gh REST adapter into \$O and puts it FIRST on the controller PATH (#2039)"
# MEASURED 2026-10-18 on `pi-cell-2`: the adapter lived ONLY in the pinned harness, so the
# per-candidate pre-flight (`gh issue view` / `gh pr list`, both GraphQL) could not certify ONE
# candidate while the GraphQL budget was exhausted — every candidate came back INCOMPLETE, the refresh
# ABORTed, and the cell dispatched NOTHING for the whole refusal, with the REST budget at 1952/5000 and
# the log saying only `FAILED rc=1 (transient — retried next cycle)`. `install.sh` seeds this adapter on
# the Mac (`install.sh:789-884`); the cell path seeded `gh-limit` + `gh-limit.py` and never it.
# ⛔ THE FIXTURE CARRIES THE REAL ADAPTER AND THE REAL LIMIT LAYER, not stubs: `check` probes whether the
# box can RUN it and the adapter resolves `$SELF_DIR/../gh-limit.py` = `$O/gh-limit.py`, so a stub would
# let a broken seed pass. `gh` itself IS a stub, and it is what the adapter must find at the END of its
# walk — past both seeded shim directories.
# ⛔ IT SEEDS ITS OWN `bin`, AND THAT IS DELIBERATE: `P` is re-pointed at `$T/peer` (:3259) long before
# this section, so borrowing `$P/bin` gave an EMPTY stub dir — `check` then found the host's real `gh`
# and refused with "gh not authenticated", which read as five #2039 defects (measured). A fixture that
# silently loses its stubs is worse than one that never had them.
QT="$T/gh-rest-2039"; mkdir -p "$QT/home" "$QT/o" "$QT/bin" "$QT/pin"
seed_provider_store "$QT/home" || { echo "FATAL: #2039 fixture: cannot seed the provider store"; exit 1; }
stub_recorder_libs "$QT/home/.pi/agent/scripts"   # #4105: every DECLARED sibling (also creates .../scripts/)
printf '#!/bin/bash\nexit 0\n' > "$QT/home/.pi/agent/scripts/record-review.sh"
chmod +x "$QT/home/.pi/agent/scripts/record-review.sh"
stub_rail "$QT/home/.pi/agent/scripts"   # #2176: `check` certifies a cell only with the rail closure
printf '#!/bin/bash\nexit 0\n' > "$QT/bin/gh"; chmod +x "$QT/bin/gh"
stub_missing "$QT/bin" pi
# A RECORDING tmux double: the controller's own command line is the surface the issue is about, so it is
# read back from the argv rather than inferred from a comment.
cat > "$QT/bin/tmux" <<SH
#!/bin/bash
case "\${1:-}" in
  has-session) [ -f "$QT/tmuxup" ] && exit 0; exit 1 ;;
  new-session) printf '%s\n' "\$*" >> "$QT/sessions.log"; : > "$QT/tmuxup"; exit 0 ;;
  ls)          [ -f "$QT/tmuxup" ] && echo orch || true; exit 0 ;;
  *) exit 0 ;;
esac
SH
chmod +x "$QT/bin/tmux"
git clone -q --bare "$AI_ORIGIN" "$QT/ai-origin.git" || { echo "FATAL: #2039 fixture: cannot clone the suite's bare origin"; exit 1; }
# ⛔ `-b main`: the bare origin's HEAD still names the default `master`, so a plain clone of it checks
# NOTHING out and every arm below would grade an empty tree (measured: "remote HEAD refers to
# nonexistent ref", then "no gh-rest in the shipped harness").
git clone -q -b main "$QT/ai-origin.git" "$QT/ai" || { echo "FATAL: #2039 fixture: cannot clone the harness checkout"; exit 1; }
# ⛔ AN IDENTITY BEFORE THE COMMIT, AND NO `>/dev/null` OVER IT. The clone carries none, so the commit
# adding the shims fails ("Author identity unknown"); swallowed, that left `origin/main` WITHOUT them and
# every seed arm graded a harness that ships only `*.sh` — the exact silent shape this suite refuses.
git -C "$QT/ai" config user.email test@test.local
git -C "$QT/ai" config user.name test
git -C "$QT/ai" config commit.gpgsign false
QTH="$QT/ai/scripts/orchestrator-harness"
cp -R "$HERE/orchestrator-harness/gh-rest" "$QTH/gh-rest" || { echo "FATAL: #2039 fixture: no gh-rest in the shipped harness"; exit 1; }
mkdir -p "$QTH/gh-limit"
cp "$HERE/orchestrator-harness/gh-limit/gh" "$QTH/gh-limit/gh" || { echo "FATAL: #2039 fixture: cannot stage gh-limit/gh"; exit 1; }
cp "$HERE/orchestrator-harness/gh-limit.py" "$QTH/gh-limit.py" || { echo "FATAL: #2039 fixture: cannot stage gh-limit.py"; exit 1; }
# A CONTROLLER THAT SAYS WHAT ITS PATH IS, so the SERVICE-MODE arm measures the environment the
# controller really gets. Every other arm ignores it.
printf '#!/bin/bash\nprintf "ORCHLOOP-PATH=%%s\\n" "$PATH"\n' > "$QTH/orch-loop.sh"
git -C "$QT/ai" add -A || { echo "FATAL: #2039 fixture: cannot stage the shims"; exit 1; }
git -C "$QT/ai" commit -q -m 'harness ships the gh shims (#2039 fixture)' || { echo "FATAL: #2039 fixture: cannot commit the shims"; exit 1; }
git -C "$QT/ai" push -q origin main || { echo "FATAL: #2039 fixture: cannot push the shims"; exit 1; }
git -C "$QT/ai" fetch -q origin || { echo "FATAL: #2039 fixture: cannot fetch"; exit 1; }
ai_init_repo "$QT/repo"
QT_RC=0; QT_OUT=''
g2039() { # <sub> [args]; ORCH_FOREGROUND is pinned by the caller, never inherited (this box is service-managed)
  rm -f "$QT/tmuxup"
  QT_OUT="$(PATH="$QT/bin:$PATH" CELL_HOME="$QT/home" ENV_FILE="$QT/keys.env" SESSION="ai2039-$$" \
            O="$QT/o" REPO="$QT/repo" OR=daniel-ospina/tortoise HARNESS_REPO="$QT/ai" HARNESS_FETCH=0 \
            HARNESS_REF=origin/main HARNESS_PIN_DIR="$QT/pin" HARNESS_PIN_FILE="$QT/home/.harness-path" \
            HARNESS="$QTH" ORCH_FOREGROUND="${QT_FG:-0}" bash "$SUP" "$@" 2>&1)"
  QT_RC=$?
}

# (a) SEEDING — the issue's own indicator: the adapter LANDS in $O and is EXECUTABLE.
g2039 apply
[ "$QT_RC" -eq 0 ] && ok "apply succeeds on a harness that ships the adapter (no false block)" \
                   || bad "apply failed on the #2039 fixture: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')"
[ -x "$QT/o/gh-rest/gh" ] && ok "apply SEEDS \$O/gh-rest/gh and makes it executable — the adapter is no longer harness-only" \
                          || bad "\$O/gh-rest/gh is absent or not executable after apply: $(ls -l "$QT/o/gh-rest" 2>&1 | tr '\n' ' ')"
cmp -s "$QTH/gh-rest/gh" "$QT/o/gh-rest/gh" \
  && ok "…and it is the PINNED harness's bytes, not a copy from somewhere else" \
  || bad "\$O/gh-rest/gh differs from the harness copy — a stale adapter would answer commands this pin does not ship"
[ -x "$QT/o/gh-limit/gh" ] && [ -f "$QT/o/gh-limit.py" ] \
  && ok "…beside the limit layer the adapter resolves as \$SELF_DIR/../gh-limit.py, so the seed keeps #1988's serialisation" \
  || bad "the #2039 fixture is not the composition it claims: \$O is missing gh-limit/gh or gh-limit.py"

# (b) THE STATUS ANSWER — one line that says this box's gh IS the adapter, and which layer backs it (the
#     issue's second property: "is this box's gh actually the adapter, and is its limit layer live?").
g2039 check
[ "$QT_RC" -eq 0 ] && ok "check PASSES a cell whose pinned harness ships the adapter and whose \$O has it" \
                   || bad "check FALSE-BLOCKED a correctly seeded cell: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')"
case "$QT_OUT" in
  *"ok: gh REST adapter -> $QT/o/gh-rest"*) ok "check NAMES the adapter and where it resolved, on the green path" ;;
  *) bad "check stayed silent about the adapter it just proved runnable — the operator's 'is gh the adapter?' has no answer" ;;
esac
case "$QT_OUT" in
  *"ahead of $QT/o/gh-limit"*) ok "…and states the ORDER (adapter ahead of the limit layer), which is what makes REST win" ;;
  *) bad "check does not say the adapter sits ahead of the limit layer" ;;
esac

# (c) NON-VACUITY — the refusal must FIRE when the adapter is missing, or the arm above proves nothing.
rm -f "$QT/o/gh-rest/gh"
g2039 check
[ "$QT_RC" -ne 0 ] && ok "check REFUSES a cell whose harness ships the adapter but whose \$O lost it (the measured cell state)" \
                   || bad "check accepted a cell with no REST adapter — that is the #2039 false green, on the verb that is the last gate before start"
case "$QT_OUT" in
  *"gh-rest/gh is MISSING"*) ok "…naming the missing file and the consequence (a GraphQL exhaustion stops dispatch)" ;;
  *) bad "the refusal does not name the missing adapter: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
case "$QT_OUT" in
  *"CELL CAN RUN"*) bad "check printed CELL CAN RUN A CONTROLLER over a cell with no REST adapter" ;;
  *) ok "…and no CELL CAN RUN banner came with it" ;;
esac
g2039 apply >/dev/null 2>&1   # restore the seeded state for the arms below

# (d) PRESENT IS NOT RUNNABLE — a shim that cannot resolve the real gh exits 127 on EVERY call, which is
#     worse than an absent one (the reason cmd_check probes the gh-limit layer at all).
printf '#!/bin/bash\nexit 127\n' > "$QT/o/gh-rest/gh"; chmod +x "$QT/o/gh-rest/gh"
g2039 check
[ "$QT_RC" -ne 0 ] && ok "check REFUSES a PRESENT but UNRUNNABLE adapter (presence alone is not a pass)" \
                   || bad "check certified an adapter that exits 127 on every call — every gh call in the session would fail"
case "$QT_OUT" in
  *"cannot run gh"*) ok "…naming 'cannot run gh' rather than a generic refusal" ;;
  *) bad "the unrunnable-adapter refusal is not named: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
# ⛔ THE MODE MUTANT IS A DIFFERENT STATE AND PATH HIDES IT (fresh review, P2, measured): the kernel
# SKIPS a candidate it cannot execute and continues the search, so a mode-`-x` adapter answered from
# `$O/gh-limit/gh` and `check` certified a GraphQL-only box. Executable-but-127 is NOT that state.
chmod -x "$QT/o/gh-rest/gh"
g2039 check
[ "$QT_RC" -ne 0 ] && ok "check REFUSES an adapter that is PRESENT but NOT EXECUTABLE (PATH skips it and answers from the limit layer)" \
                   || bad "check certified a non-executable adapter — gh resolves PAST it, so the pre-flight is back on GraphQL while this box reports the adapter"
case "$QT_OUT" in
  *"NOT EXECUTABLE"*) ok "…naming the mode, so the operator is not sent to debug the adapter's own logic" ;;
  *) bad "the non-executable refusal is not named: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
chmod +x "$QT/o/gh-rest/gh"
g2039 apply >/dev/null 2>&1
g2039 check
[ "$QT_RC" -eq 0 ] && ok "a re-apply clears it (the refusal is about the file, not a latched flag)" \
                   || bad "re-apply did not restore a green check: $(printf '%s' "$QT_OUT" | tail -2 | tr '\n' ' ')"
case "$QT_OUT" in
  *"ok: gh REST adapter"*) ok "…and the green path says so again (non-vacuity in the other direction)" ;;
  *) bad "the restored cell does not report its adapter" ;;
esac

# (d2) THE SIBLING LAYER'S MODE — the SAME false PASS, one layer up (fresh review, P2). `check`'s
#      gh-limit probe was `PATH="$O/gh-limit:$PATH" gh --version`, and `gh` there is a NAME: with a
#      mode-`-x` `$O/gh-limit/gh` the kernel SKIPS it (EACCES), the search continues, and the probe was
#      answered by `$O/gh-rest/gh` or the stub in `$QT/bin` — rc=0 certifying a box whose gh-limit SHIM
#      is unrunnable, while the adapter three lines below had already been fixed for this exact class.
#      ⛔ NON-VACUITY, MEASURED: the mode arm is GREEN on the pre-fix probe (a `PATH` lookup cannot see
#      the mode at all) and the 127 arm is reached by name as readily as by path — which is precisely
#      why neither assertion existed, and why the fix needs both.
[ -x "$QT/o/gh-limit/gh" ] \
  && ok "the fixture's \$O/gh-limit/gh is executable before the mode mutant, so the arm grades the probe and not the fixture" \
  || bad "the #2039 fixture lost its \$O/gh-limit/gh — the gh-limit mode arm would pass vacuously"
chmod -x "$QT/o/gh-limit/gh"
g2039 check
[ "$QT_RC" -ne 0 ] && ok "check REFUSES a gh-limit layer that is PRESENT but NOT EXECUTABLE (PATH skips it and answers from another gh)" \
                   || bad "check certified a non-executable gh-limit shim — gh resolves PAST it, so the shim is never run (only the adapter's route through \$O/gh-limit.py serialises) while this box reports it as installed (#1988)"
case "$QT_OUT" in
  *"gh-limit layer at $QT/o/gh-limit/gh is PRESENT but NOT EXECUTABLE"*) ok "…naming the mode, so the operator is not sent to debug the layer's own logic" ;;
  *) bad "the non-executable gh-limit refusal is not named: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
chmod +x "$QT/o/gh-limit/gh"
printf '#!/bin/bash\nexit 127\n' > "$QT/o/gh-limit/gh"; chmod +x "$QT/o/gh-limit/gh"
g2039 check
[ "$QT_RC" -ne 0 ] && ok "check REFUSES a PRESENT but UNRUNNABLE gh-limit layer (a shim that cannot find the real gh exits 127 on every call)" \
                   || bad "check certified a gh-limit shim that exits 127 on every call — every gh call in the session would fail"
case "$QT_OUT" in
  *"gh-limit layer at $QT/o/gh-limit"*"cannot run gh"*) ok "…naming 'cannot run gh' for the limit layer, the way the adapter's refusal does" ;;
  *) bad "the unrunnable gh-limit refusal is not named: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
g2039 apply >/dev/null 2>&1   # restore the real layer for the arms below
g2039 check
[ "$QT_RC" -eq 0 ] && ok "a re-apply clears it and the box is green again (the refusal is about the file, not a latched flag)" \
                   || bad "re-apply did not restore a green check after the gh-limit mutants: $(printf '%s' "$QT_OUT" | tail -2 | tr '\n' ' ')"

# (e) THE TMUX PATH — the controller session's OWN command line, read back from the double. This is the
#     path the refresh pre-flight (`refresh-candidates.sh`) runs under, i.e. the surface the issue
#     measured; `lane.sh:83-84` already prefers the adapter for lanes, so the controller was the other half.
: > "$QT/sessions.log"
QT_FG=0 g2039 start
QSESS="$(grep 'orch-loop.sh' "$QT/sessions.log" 2>/dev/null | head -1)"
[ -n "$QSESS" ] && ok "the tmux path launched a CONTROLLER session (non-vacuity: this box is service-managed, so the branch is pinned)" \
                || bad "no controller new-session was recorded — the tmux arm would pass vacuously"
case "$QSESS" in
  *"PATH='$QT/o/gh-rest':'$QT/o/gh-limit':"*) ok "the controller's PATH puts \$O/gh-rest FIRST, ahead of \$O/gh-limit" ;;
  *"PATH='$QT/o/gh-limit'"*) bad "the controller PATH still starts with the LIMIT layer — the adapter is never resolved (REST wins nothing)" ;;
  *) bad "the controller PATH carries neither seeded shim: $(printf '%s' "$QSESS" | cut -c1-300)" ;;
esac
# ⛔ THE TOKENS ARE THE PATH ENTRIES, NOT THE DIRECTORY NAME (fresh review, measured: this row was
# vacuous). `grep -bo 'gh-rest'` matched the FIXTURE's own directory name FIRST — `$QT` is
# `<tmp>/gh-rest-2039`, interpolated into `ENV_FILE='…/keys.env'` at the head of the session string — so
# the offset came from the fixture path and the row stayed green under the swap mutant AND on the
# pre-fix code. `$QT/o/gh-rest` occurs only inside the PATH assignment, so its offset is the answer.
QP_R="$(printf '%s' "$QSESS" | grep -bo -- "$QT/o/gh-rest" | head -1 | cut -d: -f1)"
QP_L="$(printf '%s' "$QSESS" | grep -bo -- "$QT/o/gh-limit" | head -1 | cut -d: -f1)"
[ -n "$QP_R" ] && [ -n "$QP_L" ] && [ "$QP_R" -lt "$QP_L" ] \
  && ok "…by POSITION in the PATH assignment, not merely by presence (rest before limit)" \
  || bad "the adapter does not precede the limit layer in the session PATH (rest=${QP_R:-absent} limit=${QP_L:-absent})"

# (f) THE SERVICE-MODE PATH (#2402): there is no session string there, so the export in the foreground
#     branch is the ONLY thing that gives a service-managed controller the adapter — and this box is one.
QT_FG=1 g2039 start
QPATH="$(printf '%s' "$QT_OUT" | sed -n 's/^ORCHLOOP-PATH=//p' | head -1)"
[ -n "$QPATH" ] && ok "the service-mode controller really started (it printed its PATH)" \
                || bad "the foreground controller never ran — the service-mode arm would pass vacuously"
case ":$QPATH:" in
  ":$QT/o/gh-rest:$QT/o/gh-limit:"*) ok "the SERVICE-MODE controller's PATH is \$O/gh-rest:\$O/gh-limit:… — same order as the tmux path" ;;
  *) bad "the service-mode controller's PATH does not lead with the adapter: [$QPATH]" ;;
esac

# (g) THE STALENESS LINE — replacing a DIFFERENT adapter is SAID, the way `install.sh` says it. This
#     branch had no arm on the first push (review observation), so a mutant that deleted it stayed
#     green; a silent replacement is the state an operator cannot distinguish from "nothing changed".
printf '#!/bin/bash\nexit 0\n' > "$QT/o/gh-rest/gh"   # DIFFERENT bytes, still runnable
g2039 apply
case "$QT_OUT" in
  *"replacing a DIFFERENT $QT/o/gh-rest/gh"*) ok "apply SAYS when it replaces a different \$O/gh-rest/gh (no silent swap)" ;;
  *) bad "a differing adapter was replaced silently: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac

# (h) ADAPTER PRESENT, LIMIT HELPER ABSENT — the green path must not claim a serialisation it does not
#     have (#1988). Same arm shape as the deploy-side clause, and the state is reachable: `install.sh`
#     itself calls a missing helper survivable (the adapter fails open with a warning).
rm -f "$QT/o/gh-limit.py"
g2039 check
case "$QT_OUT" in
  *"its limit layer is $QT/o/gh-limit.py"*) bad "check claims a limit layer that is ABSENT — the operator would believe the box is serialised" ;;
  *"gh-limit.py is ABSENT"*) ok "check says the limit layer is ABSENT rather than claiming it, and still certifies the adapter" ;;
  *) bad "the adapter-without-helper state is not reported: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
g2039 apply >/dev/null 2>&1   # restore the pair for the mirror arm below

# (i) MIRROR, NOT OVERLAY — a harness that stops shipping the adapter must not leave a live copy behind
#     (the rule the *.sh workers and the gh-limit pair already follow).
rm -f "$QT/tmuxup"
git -C "$QT/ai" rm -r -q scripts/orchestrator-harness/gh-rest
git -C "$QT/ai" commit -q -m 'harness drops gh-rest (#2039 fixture)'
git -C "$QT/ai" push -q origin main
git -C "$QT/ai" fetch -q origin
g2039 apply
[ ! -e "$QT/o/gh-rest/gh" ] && ok "apply REMOVES a stale \$O/gh-rest/gh when the harness stops shipping it" \
                            || bad "a stale adapter survived a harness that no longer ships it — the box would keep translating with bytes its pin does not have"
case "$QT_OUT" in
  *"removed the stale gh-rest adapter"*) ok "…and says so, rather than removing silently" ;;
  *) bad "the mirror-away was silent: $(printf '%s' "$QT_OUT" | tail -3 | tr '\n' ' ')" ;;
esac
g2039 check
[ "$QT_RC" -eq 0 ] && ok "check does NOT refuse a pin that predates the adapter (a warning, not a false block)" \
                   || bad "check refused a cell whose HARNESS ships no adapter — an honest restart on an older pin would be blocked: $(printf '%s' "$QT_OUT" | tail -2 | tr '\n' ' ')"
case "$QT_OUT" in
  *"ships no gh-rest adapter"*) ok "…and WARNS with the consequence (the pre-flight stays on GraphQL)" ;;
  *) bad "no warning that the pin ships no adapter" ;;
esac

# (j) THE THIRD INSTALLER'S HELPER IS DEFINED BEFORE EITHER BRANCH (review finding, P2, on the first
#     push — it was a REAL hole): bash defines a function only when its defining command RUNS, so a
#     helper written inside the `gh-limit` branch is `command not found` for a harness that ships the
#     adapter WITHOUT the pair — and `deploy-crossbox.sh` is `set -uo pipefail` with no `-e`, so the
#     deploy did not die: it printed "seeded the gh REST adapter" over an EMPTY `$O/gh-rest` and
#     started the controller with a non-existent dir leading PATH. That is the #2039 defect plus a
#     false success line, on the one install path with no `check` verb behind it. Pinned by LINE
#     ORDER — the rule this suite already uses in its #2315 arms — so the hoist cannot be undone.
DC39="$HERE/deploy-crossbox.sh"
_dc_def="$(grep -n '^_seed_one() {' "$DC39" 2>/dev/null | head -1 | cut -d: -f1)"
_dc_branch="$(grep -n '^if \[ -f "\$H/gh-limit/gh"' "$DC39" 2>/dev/null | head -1 | cut -d: -f1)"
[ -n "$_dc_def" ] && [ -n "$_dc_branch" ] \
  && ok "deploy-crossbox.sh still has a top-level _seed_one and a gh-limit branch to order it before (found at :${_dc_def}/:${_dc_branch})" \
  || bad "could not locate _seed_one and the gh-limit branch in deploy-crossbox.sh — this arm would otherwise pass vacuously (def='$_dc_def' branch='$_dc_branch')"
[ -n "$_dc_def" ] && [ -n "$_dc_branch" ] && [ "$_dc_def" -lt "$_dc_branch" ] \
  && ok "…and it is defined BEFORE the branch, so the adapter seed works on a harness that ships gh-rest/gh without the limit pair" \
  || bad "deploy-crossbox.sh defines _seed_one INSIDE the gh-limit branch (def=$_dc_def branch=$_dc_branch) — a harness with the adapter but no limit pair then seeds NOTHING and logs success"

# (k) PARITY PIN (#2039, the issue's own property 4): the adapter is not a cell-only artifact, so every
#     installer that seeds the shared limit helper must seed it too. That divergence IS the defect — the
#     cell seeded `gh-limit.py` and never `gh-rest/gh` — so it is pinned by SWEEPING the shipped
#     installers rather than by naming them: adding a fourth cell install path that forgets the adapter
#     must redden HERE instead of on a cell (one already did: `deploy-crossbox.sh`).
QSEEDERS=0; QSEEDERS_BAD=""
# ⛔ ITERATE THE DIRECTORIES AND FILTER INSIDE — a `for _f in "$HERE"/*.sh …` line is the very shape the
# worker-seed guard above forbids (two or more literal `*.sh` names on one `for … in`), and it reddened
# that guard from a section that has nothing to do with worker lists (measured).
for _d in "$HERE" "$HERE/orchestrator-harness"; do
  for _f in "$_d"/*; do
    case "$_f" in *.sh) ;; *) continue ;; esac
    case "$(basename "$_f")" in *.test.sh) continue ;; esac   # fixtures are not install paths
    # A real INSTALL of the helper into a state dir (cp/mv/seed_one), not a mention in a COMMENT — the
    # review noted the regexes matched prose as readily as code, so the comment lines are stripped first
    # (the `-ge 3` floor was doing the honesty work; this makes the match itself mean "an install").
    # ⛔ HERE-STRINGS, NEVER A PIPE (#841, enforced by scripts/check-no-sigpipe-grep.sh). This suite runs
    # `set -o pipefail` (:35), so `printf '%s\n' "$_body" | grep -qE …` takes SIGPIPE (141) whenever the
    # match is EARLY and the body exceeds the ~64 KiB pipe buffer — and pipefail reports the WRITER's 141,
    # so a line that matched reads as a line that did not. Measured on this very sweep before the fix:
    # `install.sh` is >64 KiB, its `cp … gh-limit.py` matched and the pipeline still returned non-zero, so
    # `|| continue` DROPPED it — the sweep reported 2 seeders and blamed `install.sh` for not seeding the
    # adapter, i.e. the parity arm failed OPEN in the direction that reads as a real divergence.
    _body="$(grep -vE '^[[:space:]]*#' "$_f" 2>/dev/null)"
    grep -qE '(cp|mv|seed_one|_seed_one)[^|]*gh-limit\.py' <<<"$_body" || continue
    QSEEDERS=$((QSEEDERS + 1))
    grep -qE '(cp|mv|seed_one|_seed_one)[^|]*gh-rest/gh' <<<"$_body" \
      || QSEEDERS_BAD="$QSEEDERS_BAD $(basename "$_f")"
  done
done
[ "$QSEEDERS" -ge 3 ] && ok "the sweep found $QSEEDERS installer(s) that seed the gh limit layer (non-vacuity: $QSEEDERS named, not zero)" \
                      || bad "the sweep found only $QSEEDERS installer(s) seeding gh-limit.py — it is no longer reading the shipped install paths, so the parity arm would pass over anything"
[ -z "$QSEEDERS_BAD" ] && ok "EVERY installer that seeds the limit layer ALSO seeds the REST adapter — 'works on my Mac' and 'works on a cell' cannot diverge here again" \
  || bad "installer(s) seed gh-limit.py but NOT the REST adapter:$QSEEDERS_BAD — that is exactly the #2039 divergence (the pre-flight stays on GraphQL there)"
grep -qE 'seed_one "\$HARNESS/gh-rest/gh"' "$SUP" \
  && ok "cloud-cell-supervisor.sh carries a real SEED of the adapter into \$O (a seeding call, not a mention)" \
  || bad "cloud-cell-supervisor.sh no longer seeds \$O/gh-rest/gh"
grep -qE 'cp "\$HERE/gh-rest/gh"' "$HERE/orchestrator-harness/install.sh" \
  && ok "install.sh carries a real CP of the adapter (the Mac half of the same seed set)" \
  || bad "install.sh no longer copies the adapter — the Mac half of the parity is gone"


# ── §DECISION-GATE: `status` reports the owner-question gate, read-only (agent-infra#2642) ────────
# MEASURED 2026-10-24 on agent-infra cell-1: `ask-owner.py` exited 2 on all nine owner questions it
# was handed (no TypeSafe key on the box), so NOTHING reached the `owner-decision` queue while every
# lane's own report said "asked". `status` is the verb an operator runs to discover a cell's state, so
# it must answer this one — and it must READ: the WRITER is the bring-up's `check_decision_gate`, and a
# second writer of one secret is how a repaired box and a certified box drift apart.
say_case "§DECISION-GATE: status reports the owner-question gate, read-only"
DG="$T/dgate"
mkdir -p "$DG/home/.pi/agent" "$DG/bin" "$DG/o" "$DG/repo"
printf '#!/bin/sh\nexit 1\n' > "$DG/bin/tmux"      # no session on the OPERATOR's tmux server
chmod +x "$DG/bin/tmux"
: > "$DG/keys.env"
dg_sup() { PATH="$DG/bin:$PATH" CELL_HOME="$DG/home" ENV_FILE="$DG/keys.env" O="$DG/o" \
             REPO="$DG/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" \
             bash "$SUP" status 2>&1; }
OUT="$(dg_sup)"
case "$OUT" in
  *"jev: MISSING"*) ok "status prints the decision-gate state when no credential exists (jev: MISSING)" ;;
  *) bad "status does not report the missing decision-gate credential — a box that cannot queue a question still reads healthy: $OUT" ;;
esac
case "$OUT" in
  *"owner queue"*) ok "…and says what it costs (questions never reach the owner queue), not just 'jev' with no meaning" ;;
  *) bad "the MISSING line does not say what it costs: $OUT" ;;
esac
case "$OUT" in
  *"cloud-cell-bringup.sh --check"*) ok "…and names the ONE command that repairs it" ;;
  *) bad "the MISSING line does not name the repairer: $OUT" ;;
esac
[ ! -e "$DG/home/.pi/agent/jev-config.json" ] \
  && ok "…and status WROTE NOTHING (the bring-up is the only writer of that credential)" \
  || bad "status MINTED a decision-gate credential — two writers of one secret is the drift this gate prevents"
# The store path: one hand-written 0600 store is enough, and it is read as configured.
printf '{"apiKey":"sk_store_only","model":"jev-latest"}\n' > "$DG/home/.pi/agent/jev-config.json"
chmod 600 "$DG/home/.pi/agent/jev-config.json"
OUT="$(dg_sup)"
case "$OUT" in
  *"jev: configured"*"jev-config.json"*) ok "status reads an existing 0600 store as configured, naming the file it read" ;;
  *) bad "status did not read the provisioned store as configured: $OUT" ;;
esac
# ⛔ A WRONG-TYPED apiKey IS NOT `configured` (#2642 review). The reader stringified a truthy
# non-string, so `{"apiKey":{"a":1}}` read as configured while `ask-owner.py` builds
# `Bearer {'a': 1}` from the raw value and gets a 401 — the operator would be told the gate works on a
# box where it cannot score a single question. The bring-up's `jev_store_state` and the writer
# `write_jev_store` both already require a string; both surfaces must answer alike.
printf '{"apiKey":{"a":1},"model":"jev-latest"}\n' > "$DG/home/.pi/agent/jev-config.json"
chmod 600 "$DG/home/.pi/agent/jev-config.json"
OUT="$(dg_sup)"
case "$OUT" in
  *"jev: configured"*) bad "status called a wrong-typed apiKey configured — ask-owner.py cannot send it (Bearer {'a': 1} → 401), so every question is UNSCORED: $OUT" ;;
  *"jev: MISSING"*) ok "a wrong-typed apiKey is NOT read as configured (only a JSON string is a credential the gate can send)" ;;
  *) bad "a wrong-typed apiKey is reported as neither configured nor MISSING: $OUT" ;;
esac
# The FILE is the contract: an ambient export reaches no worker (tmux serves the session the SERVER's
# environment), so it must be reported as the near-miss it is rather than as configured.
rm -f "$DG/home/.pi/agent/jev-config.json"
OUT="$(TYPESAFE_API_KEY=sk_ambient dg_sup)"
case "$OUT" in
  *"NOT in"*) ok "an AMBIENT-only key is reported as a near-miss, not as configured (a lane sources the file)" ;;
  *"jev: configured"*) bad "status called an ambient-only key configured — that is the state a worker has no key in: $OUT" ;;
  *) bad "an ambient-only key is reported with no explanation: $OUT" ;;
esac
# …and the FILE does count, because a lane sources it.
printf 'TYPESAFE_API_KEY=sk_in_file\n' > "$DG/keys.env"
OUT="$(dg_sup)"
case "$OUT" in
  *"jev: configured"*"keys.env"*) ok "a key the keys.env FILE carries IS configured (a lane sources that file itself)" ;;
  *) bad "a keys.env-delivered key was not read as configured: $OUT" ;;
esac
# ⛔ A WHITESPACE-ONLY VALUE IS NOT A KEY ON THIS SURFACE EITHER (#2642 review). The `keys.env` arm
# tested `-n` with no trim, so a blanked key printed `jev: configured … ask-owner.py can score a
# question` — while `ask-owner.py::_key()` strips and REJECTS the same value, takes the unkeyed branch,
# and exits 2 on every question. That is exactly the "status certifies a dead decision gate" failure
# this gate exists to prevent, and it is the population `status` exists for: cells brought up before
# the gate existed, where no bring-up has run to refuse the box. The bring-up's `jev_key_var` and this
# function's own store arm already trim; this arm must apply the same rule.
printf 'TYPESAFE_API_KEY="   "\n' > "$DG/keys.env"
OUT="$(dg_sup)"
case "$OUT" in
  *"jev: configured"*) bad "status called a WHITESPACE-ONLY keys.env value configured — ask-owner.py strips it and rejects it, so every question exits 2 and nothing reaches the queue: $OUT" ;;
  *"jev: MISSING"*) ok "a WHITESPACE-ONLY keys.env value is NOT configured (ask-owner.py trims it and finds no key)" ;;
  *"NOT in"*) ok "a WHITESPACE-ONLY keys.env value is NOT configured (reported as the near-miss it is)" ;;
  *) bad "a whitespace-only keys.env value is reported as neither configured nor MISSING: $OUT" ;;
esac
[ ! -e "$DG/home/.pi/agent/jev-config.json" ] \
  && ok "…and it still WROTE NOTHING for a blank value (the bring-up remains the only writer)" \
  || bad "status MINTED a store while judging a blank keys.env value"
# …and the SAME rule for the ambient arm: a blank export is not a key, so it is the MISSING line's
# business. Reporting it as "a key is set in THIS shell but NOT in the FILE" would name a near-miss that
# does not exist (`ask-owner.py` trims it and finds no key either).
OUT="$(TYPESAFE_API_KEY='   ' dg_sup)"
case "$OUT" in
  *"NOT in"*) bad "a WHITESPACE-ONLY ambient export is reported as a key set in this shell — ask-owner.py trims it and finds no key, so that near-miss does not exist: $OUT" ;;
  *"jev: MISSING"*) ok "…a whitespace-only AMBIENT export is MISSING, not a near-miss (one trimming rule on every arm)" ;;
  *) bad "a whitespace-only ambient export is reported as neither MISSING nor a near-miss: $OUT" ;;
esac

say_case "FIFO / non-regular pin files fail closed loudly without blocking on open (#2941)"
FP="$T/fifopin"; FP_DEAD="$(pinsha "$AI" 12)"
mkdir -p "$FP/bin" "$FP/home/.pi/agent/state" "$FP/o" "$FP/pin/$FP_DEAD/scripts/orchestrator-harness" "$FP/untracked"
printf '#!/bin/sh\nexit 1\n' > "$FP/bin/tmux"; chmod +x "$FP/bin/tmux"
: > "$FP/keys.env"
ai_init_repo "$FP/repo"
ai_worktree "$FP/wt"
FP_H="$FP/wt/scripts/orchestrator-harness"
mkdir -p "$FP/proc-neutral/4242/fd" "$FP/neutral" "$FP/pin-ctrl/$FP_DEAD/scripts/orchestrator-harness"
printf 'bash\0%s\0' "$FP/neutral" > "$FP/proc-neutral/4242/cmdline"
ln -sfn "$FP/neutral" "$FP/proc-neutral/4242/cwd"
ln -sfn /bin/bash "$FP/proc-neutral/4242/exe"
: > "$FP/neutral/f"
ln -sfn "$FP/neutral/f" "$FP/proc-neutral/4242/fd/3"
printf '%s\n' "$FP_H" > "$FP/pin-ctrl-file"
mkfifo "$FP/fifo-a" "$FP/fifo-b" "$FP/fifo-c" "$FP/fifo-d" "$FP/fifo-w"

# (1) Top-level resolution (HARNESS="") with FIFO HARNESS_PIN_FILE
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/fifo-a" bash "$SUP" check >"$FP/t1.out" 2>&1
T1_RC=$?; T1_OUT="$(cat "$FP/t1.out")"
[ "$T1_RC" -ne 0 ] && [ "$T1_RC" -ne 124 ] \
  && ok "top-level resolution refuses FIFO HARNESS_PIN_FILE without hanging (rc=$T1_RC)" \
  || bad "top-level resolution failed or hung on FIFO HARNESS_PIN_FILE (rc=$T1_RC): $T1_OUT"
grep -qF "NOT A REGULAR FILE" <<<"$T1_OUT" \
  && ok "…and names NOT A REGULAR FILE" \
  || bad "…and did NOT name NOT A REGULAR FILE: $T1_OUT"

# (2) cmd_check explicit missing HARNESS (bypasses top-level) with FIFO HARNESS_PIN_FILE
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/missing-harness" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/fifo-b" bash "$SUP" check >"$FP/t2.out" 2>&1
T2_RC=$?; T2_OUT="$(cat "$FP/t2.out")"
[ "$T2_RC" -ne 0 ] && [ "$T2_RC" -ne 124 ] \
  && ok "cmd_check refuses FIFO HARNESS_PIN_FILE without hanging when HARNESS is missing (rc=$T2_RC)" \
  || bad "cmd_check failed or hung on FIFO HARNESS_PIN_FILE (rc=$T2_RC): $T2_OUT"
grep -qF "NOT A REGULAR FILE" <<<"$T2_OUT" \
  && ok "…and names NOT A REGULAR FILE" \
  || bad "…and did NOT name NOT A REGULAR FILE: $T2_OUT"

# (3-control) cmd_prune with valid regular HARNESS_PIN_FILE and hermetic neutral PIN_PROC_ROOT deletes superseded pin
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  PIN_PROC_ROOT="$FP/proc-neutral" HARNESS_PIN_DIR="$FP/pin-ctrl" HARNESS_PIN_FILE="$FP/pin-ctrl-file" \
  bash "$SUP" prune --caches >"$FP/t3ctrl.out" 2>&1
T3C_RC=$?; T3C_OUT="$(cat "$FP/t3ctrl.out")"
[ "$T3C_RC" -eq 0 ] \
  && ok "cmd_prune succeeds with valid regular HARNESS_PIN_FILE under neutral PIN_PROC_ROOT (rc=0)" \
  || bad "cmd_prune failed on T3-control valid pin file (rc=$T3C_RC): $T3C_OUT"
[ ! -d "$FP/pin-ctrl/$FP_DEAD" ] \
  && ok "…and reclaimed superseded pin directory in positive control" \
  || bad "cmd_prune failed to reclaim $FP/pin-ctrl/$FP_DEAD in T3-control: $T3C_OUT"

# (3) cmd_prune explicit HARNESS (bypasses top-level) with FIFO HARNESS_PIN_FILE
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  PIN_PROC_ROOT="$FP/proc-neutral" HARNESS_PIN_DIR="$FP/pin" HARNESS_PIN_FILE="$FP/fifo-d" bash "$SUP" prune --caches >"$FP/t3.out" 2>&1
T3_RC=$?; T3_OUT="$(cat "$FP/t3.out")"
[ "$T3_RC" -ne 0 ] && [ "$T3_RC" -ne 124 ] \
  && ok "cmd_prune refuses FIFO HARNESS_PIN_FILE without hanging (rc=$T3_RC)" \
  || bad "cmd_prune failed or hung on FIFO HARNESS_PIN_FILE (rc=$T3_RC): $T3_OUT"
grep -qF "NOT A REGULAR FILE" <<<"$T3_OUT" \
  && ok "…and names NOT A REGULAR FILE" \
  || bad "…and did NOT name NOT A REGULAR FILE: $T3_OUT"
[ -d "$FP/pin/$FP_DEAD" ] \
  && ok "…and spared superseded pins instead of deleting blind" \
  || bad "cmd_prune deleted pin directory despite non-regular pin record"

# (4) cmd_status with explicit HARNESS and FIFO HARNESS_PIN
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/absent-pin" HARNESS_PIN="$FP/fifo-c" bash "$SUP" status >"$FP/t4.out" 2>&1
T4_RC=$?; T4_OUT="$(cat "$FP/t4.out")"
[ "$T4_RC" -eq 0 ] \
  && ok "cmd_status handles FIFO HARNESS_PIN cleanly without hanging (rc=0)" \
  || bad "cmd_status hung or failed on FIFO HARNESS_PIN (rc=$T4_RC): $T4_OUT"
grep -qF "PIN NOT A REGULAR FILE" <<<"$T4_OUT" \
  && ok "…and reports PIN NOT A REGULAR FILE" \
  || bad "…and did NOT report PIN NOT A REGULAR FILE: $T4_OUT"

# (5) cmd_apply write-side FIFO HARNESS_PIN_FILE (explicit untracked HARNESS bypasses top-level and differs from want)
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$FP/pin" HARNESS_PIN_FILE="$FP/fifo-w" bash "$SUP" apply >"$FP/t5.out" 2>&1
T5_RC=$?; T5_OUT="$(cat "$FP/t5.out")"
[ "$T5_RC" -ne 0 ] && [ "$T5_RC" -ne 124 ] \
  && ok "cmd_apply refuses write to FIFO HARNESS_PIN_FILE without hanging (rc=$T5_RC)" \
  || bad "cmd_apply failed or hung writing FIFO HARNESS_PIN_FILE (rc=$T5_RC): $T5_OUT"
grep -qF "NOT A REGULAR FILE" <<<"$T5_OUT" \
  && ok "…and names NOT A REGULAR FILE" \
  || bad "…and did NOT name NOT A REGULAR FILE: $T5_OUT"

say_case "Unsearchable/unresolvable pin ancestors fail closed and harness_apply rejects symlinks before worktree work (#4787)"
ln -s "$FP/no-such-ancestor" "$FP/dangling-anc"

# (6a) UID-independent dangling-symlink ancestor: top-level resolution (HARNESS="") refuses instead of sibling fallback
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/dangling-anc/.harness-path" bash "$SUP" check >"$FP/t6a.out" 2>&1
T6A_RC=$?; T6A_OUT="$(cat "$FP/t6a.out")"
[ "$T6A_RC" -ne 0 ] && [ "$T6A_RC" -ne 124 ] \
  && ok "top-level resolution refuses dangling-symlink ancestor instead of falling back (rc=$T6A_RC)" \
  || bad "top-level resolution accepted or hung on dangling-symlink ancestor (rc=$T6A_RC): $T6A_OUT"
grep -qF "is not readable — refusing to guess" <<<"$T6A_OUT" \
  && ok "…and names is not readable — refusing to guess" \
  || bad "…and did NOT name is not readable — refusing to guess: $T6A_OUT"

# (6b) UID-independent dangling-symlink ancestor: cmd_prune refuses and spares superseded pin
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  PIN_PROC_ROOT="$FP/proc-neutral" HARNESS_PIN_DIR="$FP/pin" HARNESS_PIN_FILE="$FP/dangling-anc/.harness-path" \
  bash "$SUP" prune --caches >"$FP/t6b.out" 2>&1
T6B_RC=$?; T6B_OUT="$(cat "$FP/t6b.out")"
[ "$T6B_RC" -ne 0 ] && [ "$T6B_RC" -ne 124 ] \
  && ok "cmd_prune refuses dangling-symlink ancestor (rc=$T6B_RC)" \
  || bad "cmd_prune succeeded or hung on dangling-symlink ancestor (rc=$T6B_RC): $T6B_OUT"
[ -d "$FP/pin/$FP_DEAD" ] \
  && ok "…and spared superseded pin behind dangling-symlink ancestor" \
  || bad "cmd_prune deleted superseded pin despite dangling-symlink ancestor"

# (6c) UID-independent dangling-symlink ancestor: cmd_status reports PIN UNREADABLE (not PIN EMPTY)
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/absent-pin" HARNESS_PIN="$FP/dangling-anc/HARNESS-PIN" bash "$SUP" status >"$FP/t6c.out" 2>&1
T6C_RC=$?; T6C_OUT="$(cat "$FP/t6c.out")"
[ "$T6C_RC" -eq 0 ] \
  && ok "cmd_status completes cleanly on dangling-symlink ancestor (rc=0)" \
  || bad "cmd_status failed on dangling-symlink ancestor (rc=$T6C_RC): $T6C_OUT"
grep -qF "PIN UNREADABLE" <<<"$T6C_OUT" \
  && ok "…and reports PIN UNREADABLE" \
  || bad "…and did NOT report PIN UNREADABLE: $T6C_OUT"
! grep -qF "PIN EMPTY" <<<"$T6C_OUT" \
  && ok "…and does NOT report PIN EMPTY" \
  || bad "cmd_status misreported PIN EMPTY behind dangling-symlink ancestor: $T6C_OUT"

# (7) chmod 000 unsearchable ancestor holding regular pin files (skipped only when uid=0)
mkdir -p "$FP/locked-anc" "$FP/pin-anc"
printf '%s\n' "$FP_H" > "$FP/locked-anc/.harness-path"
printf '%s\n' "$(git -C "$FP/wt" rev-parse HEAD)" > "$FP/locked-anc/HARNESS-PIN"
if [ "$(id -u)" -eq 0 ]; then
  echo "  ⏭ SKIP: running as root — chmod 000 does not deny ancestor search"
else
  chmod 000 "$FP/locked-anc"
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" HARNESS_PIN_DIR="$FP/pin" \
    HARNESS_PIN_FILE="$FP/locked-anc/.harness-path" bash "$SUP" check >"$FP/t7a.out" 2>&1
  T7A_RC=$?; chmod 700 "$FP/locked-anc"; T7A_OUT="$(cat "$FP/t7a.out")"
  [ "$T7A_RC" -ne 0 ] && [ "$T7A_RC" -ne 124 ] \
    && ok "top-level resolution refuses chmod 000 ancestor instead of sibling fallback (rc=$T7A_RC)" \
    || bad "top-level resolution accepted or hung on chmod 000 ancestor (rc=$T7A_RC): $T7A_OUT"
  grep -qF "is not readable — refusing to guess" <<<"$T7A_OUT" \
    && ok "…and names is not readable — refusing to guess" \
    || bad "…and did NOT name is not readable — refusing to guess: $T7A_OUT"

  chmod 000 "$FP/locked-anc"
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
    PIN_PROC_ROOT="$FP/proc-neutral" HARNESS_PIN_DIR="$FP/pin" HARNESS_PIN_FILE="$FP/locked-anc/.harness-path" \
    bash "$SUP" prune --caches >"$FP/t7b.out" 2>&1
  T7B_RC=$?; chmod 700 "$FP/locked-anc"; T7B_OUT="$(cat "$FP/t7b.out")"
  [ "$T7B_RC" -ne 0 ] && [ "$T7B_RC" -ne 124 ] \
    && ok "cmd_prune refuses chmod 000 ancestor (rc=$T7B_RC)" \
    || bad "cmd_prune succeeded or hung on chmod 000 ancestor (rc=$T7B_RC): $T7B_OUT"
  [ -d "$FP/pin/$FP_DEAD" ] \
    && ok "…and spared superseded pin behind chmod 000 ancestor" \
    || bad "cmd_prune deleted superseded pin despite chmod 000 ancestor"

  chmod 000 "$FP/locked-anc"
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_PIN_DIR="$FP/pin" \
    HARNESS_PIN_FILE="$FP/absent-pin" HARNESS_PIN="$FP/locked-anc/HARNESS-PIN" bash "$SUP" status >"$FP/t7c.out" 2>&1
  T7C_RC=$?; chmod 700 "$FP/locked-anc"; T7C_OUT="$(cat "$FP/t7c.out")"
  [ "$T7C_RC" -eq 0 ] \
    && ok "cmd_status completes cleanly on chmod 000 ancestor (rc=0)" \
    || bad "cmd_status failed on chmod 000 ancestor (rc=$T7C_RC): $T7C_OUT"
  grep -qF "PIN UNREADABLE" <<<"$T7C_OUT" \
    && ok "…and reports PIN UNREADABLE on chmod 000 ancestor" \
    || bad "…and did NOT report PIN UNREADABLE: $T7C_OUT"
  ! grep -qF "PIN EMPTY" <<<"$T7C_OUT" \
    && ok "…and does NOT report PIN EMPTY on chmod 000 ancestor" \
    || bad "cmd_status misreported PIN EMPTY behind chmod 000 ancestor: $T7C_OUT"

  chmod 000 "$FP/locked-anc"
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
    HARNESS_PIN_DIR="$FP/pin-anc" HARNESS_PIN_FILE="$FP/locked-anc/.harness-path" bash "$SUP" apply >"$FP/t7d.out" 2>&1
  T7D_RC=$?; chmod 700 "$FP/locked-anc"; T7D_OUT="$(cat "$FP/t7d.out")"
  [ "$T7D_RC" -ne 0 ] && [ "$T7D_RC" -ne 124 ] \
    && ok "cmd_apply refuses chmod 000 ancestor before worktree creation (rc=$T7D_RC)" \
    || bad "cmd_apply succeeded or hung on chmod 000 ancestor (rc=$T7D_RC): $T7D_OUT"
  [ -z "$(ls -A "$FP/pin-anc" 2>/dev/null)" ] \
    && ok "…and created zero worktrees under pin-anc" \
    || bad "cmd_apply mutated pin-anc before failing on chmod 000 ancestor"
fi

# (8) harness_apply symlinked HARNESS_PIN_FILE guard is hoisted ahead of worktree creation and cur==want no-op
mkdir -p "$FP/pin-sym-changed" "$FP/pin-sym-unchanged"
printf 'keep\n' > "$FP/sym-target"
ln -s "$FP/sym-target" "$FP/pin-sym"

# (8a) changed path: differs from want -> refuses SYMLINK, spares target, creates zero worktrees
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$FP/pin-sym-changed" HARNESS_PIN_FILE="$FP/pin-sym" bash "$SUP" apply >"$FP/t8a.out" 2>&1
T8A_RC=$?; T8A_OUT="$(cat "$FP/t8a.out")"
[ "$T8A_RC" -ne 0 ] && [ "$T8A_RC" -ne 124 ] \
  && ok "cmd_apply changed path refuses symlinked HARNESS_PIN_FILE (rc=$T8A_RC)" \
  || bad "cmd_apply changed path accepted or hung on symlinked HARNESS_PIN_FILE (rc=$T8A_RC): $T8A_OUT"
grep -qF "SYMLINK" <<<"$T8A_OUT" \
  && ok "…and names SYMLINK" \
  || bad "…and did NOT name SYMLINK: $T8A_OUT"
[ -L "$FP/pin-sym" ] && [ "$(cat "$FP/sym-target" 2>/dev/null)" = "keep" ] \
  && ok "…and left symlink and target untouched" \
  || bad "cmd_apply overwrote or damaged symlink target"
[ -z "$(ls -A "$FP/pin-sym-changed" 2>/dev/null)" ] \
  && ok "…and created zero worktrees before failing" \
  || bad "cmd_apply created worktrees before checking symlinked HARNESS_PIN_FILE"

# (8b) unchanged path: clean worktree at HEAD==want -> refuses SYMLINK instead of silent no-op rc=0
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$FP/pin-sym-unchanged" HARNESS_PIN_FILE="$FP/pin-sym" bash "$SUP" apply >"$FP/t8b.out" 2>&1
T8B_RC=$?; T8B_OUT="$(cat "$FP/t8b.out")"
[ "$T8B_RC" -ne 0 ] && [ "$T8B_RC" -ne 124 ] \
  && ok "cmd_apply unchanged no-op path refuses symlinked HARNESS_PIN_FILE (rc=$T8B_RC)" \
  || bad "cmd_apply unchanged path silently skipped symlinked HARNESS_PIN_FILE check (rc=$T8B_RC): $T8B_OUT"
grep -qF "SYMLINK" <<<"$T8B_OUT" \
  && ok "…and names SYMLINK on unchanged path" \
  || bad "…and did NOT name SYMLINK on unchanged path: $T8B_OUT"
[ -L "$FP/pin-sym" ] && [ "$(cat "$FP/sym-target" 2>/dev/null)" = "keep" ] \
  && ok "…and left symlink intact on unchanged path" \
  || bad "cmd_apply unchanged path altered symlink or target"

# (9) #4800: harness_apply preserves umask-derived O_CREAT mode (0666 & ~umask) instead of mktemp's fixed 0600
_mode_of() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}
mkdir -p "$FP/pin-m022-file" "$FP/pin-m077-file" "$FP/pin-m027-file"
(
  umask 022
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
    HARNESS_PIN_DIR="$FP/pin-m022" HARNESS_PIN_FILE="$FP/pin-m022-file/.harness-path" bash "$SUP" apply >"$FP/t9a.out" 2>&1
)
T9A_RC=$?; T9A_MODE="$(_mode_of "$FP/pin-m022-file/.harness-path" 2>/dev/null || true)"
[ "$T9A_RC" -eq 0 ] && [ "$T9A_MODE" = "644" ] \
  && ok "cmd_apply honors umask 022 -> mode 644 (not mktemp 600)" \
  || bad "cmd_apply under umask 022 got rc=$T9A_RC mode=$T9A_MODE: $(cat "$FP/t9a.out" 2>/dev/null)"
grep -q '/scripts/orchestrator-harness$' "$FP/pin-m022-file/.harness-path" 2>/dev/null \
  && ok "…and wrote the applied harness path" \
  || bad "cmd_apply did not write harness path under umask 022"

(
  umask 077
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
    HARNESS_PIN_DIR="$FP/pin-m077" HARNESS_PIN_FILE="$FP/pin-m077-file/.harness-path" bash "$SUP" apply >"$FP/t9b.out" 2>&1
)
T9B_RC=$?; T9B_MODE="$(_mode_of "$FP/pin-m077-file/.harness-path" 2>/dev/null || true)"
[ "$T9B_RC" -eq 0 ] && [ "$T9B_MODE" = "600" ] \
  && ok "cmd_apply honors umask 077 -> mode 600 (not hardcoded 644)" \
  || bad "cmd_apply under umask 077 got rc=$T9B_RC mode=$T9B_MODE: $(cat "$FP/t9b.out" 2>/dev/null)"

printf '%s\n' "$FP_H" > "$FP/pin-m027-file/.harness-path"
chmod 600 "$FP/pin-m027-file/.harness-path"
(
  umask 027
  tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
    REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
    HARNESS_PIN_DIR="$FP/pin-m027" HARNESS_PIN_FILE="$FP/pin-m027-file/.harness-path" bash "$SUP" apply >"$FP/t9c.out" 2>&1
)
T9C_RC=$?; T9C_MODE="$(_mode_of "$FP/pin-m027-file/.harness-path" 2>/dev/null || true)"
[ "$T9C_RC" -eq 0 ] && [ "$T9C_MODE" = "640" ] \
  && ok "cmd_apply overwriting 600 under umask 027 -> mode 640" \
  || bad "cmd_apply overwriting 600 under umask 027 got rc=$T9C_RC mode=$T9C_MODE: $(cat "$FP/t9c.out" 2>/dev/null)"

# (10) #4800: _rpr_had_slash rejects trailing slash over a regular file across check, prune, and status
printf '%s\n' "$FP_H" > "$FP/reg-pin"
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/reg-pin/" bash "$SUP" check >"$FP/t10a.out" 2>&1
T10A_RC=$?; T10A_OUT="$(cat "$FP/t10a.out")"
[ "$T10A_RC" -ne 0 ] && [ "$T10A_RC" -ne 124 ] && grep -qF "NOT A REGULAR FILE" <<<"$T10A_OUT" \
  && ok "cmd_check rejects trailing-slash regular HARNESS_PIN_FILE (_rpr_had_slash, rc=$T10A_RC)" \
  || bad "cmd_check accepted trailing-slash regular HARNESS_PIN_FILE (rc=$T10A_RC): $T10A_OUT"

tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  PIN_PROC_ROOT="$FP/proc-neutral" HARNESS_PIN_DIR="$FP/pin" HARNESS_PIN_FILE="$FP/reg-pin//" \
  bash "$SUP" prune --caches >"$FP/t10b.out" 2>&1
T10B_RC=$?; T10B_OUT="$(cat "$FP/t10b.out")"
[ "$T10B_RC" -ne 0 ] && [ "$T10B_RC" -ne 124 ] && grep -qF "NOT A REGULAR FILE" <<<"$T10B_OUT" && [ -d "$FP/pin/$FP_DEAD" ] \
  && ok "cmd_prune rejects trailing-slash regular HARNESS_PIN_FILE and spares pins (rc=$T10B_RC)" \
  || bad "cmd_prune accepted trailing-slash regular HARNESS_PIN_FILE (rc=$T10B_RC): $T10B_OUT"

tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_PIN_DIR="$FP/pin" \
  HARNESS_PIN_FILE="$FP/absent-pin" HARNESS_PIN="$FP/reg-pin/" bash "$SUP" status >"$FP/t10c.out" 2>&1
T10C_RC=$?; T10C_OUT="$(cat "$FP/t10c.out")"
[ "$T10C_RC" -eq 0 ] && grep -qF "PIN NOT A REGULAR FILE" <<<"$T10C_OUT" \
  && ok "cmd_status reports PIN NOT A REGULAR FILE for trailing-slash regular HARNESS_PIN (rc=0)" \
  || bad "cmd_status mishandled trailing-slash regular HARNESS_PIN (rc=$T10C_RC): $T10C_OUT"

# (11) #4800: _hpf_had_slash rejects trailing slash on nonexistent (changed) and existing (unchanged) HARNESS_PIN_FILE
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$FP/pin-hpf-new" HARNESS_PIN_FILE="$FP/new-pin/" bash "$SUP" apply >"$FP/t11a.out" 2>&1
T11A_RC=$?; T11A_OUT="$(cat "$FP/t11a.out")"
[ "$T11A_RC" -ne 0 ] && [ "$T11A_RC" -ne 124 ] && grep -qF "NOT A REGULAR FILE" <<<"$T11A_OUT" \
  && [ ! -e "$FP/new-pin" ] && [ -z "$(ls -A "$FP/pin-hpf-new" 2>/dev/null)" ] \
  && ok "cmd_apply changed path rejects trailing-slash nonexistent HARNESS_PIN_FILE before worktree creation (rc=$T11A_RC)" \
  || bad "cmd_apply mishandled trailing-slash nonexistent HARNESS_PIN_FILE (rc=$T11A_RC): $T11A_OUT"

printf 'keep\n' > "$FP/reg-keep"
tb_timeout 10 env PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
  REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP_H" HARNESS_REPO="$AI" HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$FP/pin-hpf-keep" HARNESS_PIN_FILE="$FP/reg-keep/" bash "$SUP" apply >"$FP/t11b.out" 2>&1
T11B_RC=$?; T11B_OUT="$(cat "$FP/t11b.out")"
[ "$T11B_RC" -ne 0 ] && [ "$T11B_RC" -ne 124 ] && grep -qF "NOT A REGULAR FILE" <<<"$T11B_OUT" \
  && [ "$(cat "$FP/reg-keep" 2>/dev/null)" = "keep" ] && [ -z "$(ls -A "$FP/pin-hpf-keep" 2>/dev/null)" ] \
  && ok "cmd_apply unchanged path rejects trailing-slash regular HARNESS_PIN_FILE without altering target (rc=$T11B_RC)" \
  || bad "cmd_apply unchanged path mishandled trailing-slash regular HARNESS_PIN_FILE (rc=$T11B_RC): $T11B_OUT"

# (12) #4800: empty HARNESS_PIN_FILE (set AFTER sourcing to bypass :1980 defaulting) dies before worktree creation
mkdir -p "$FP/pin-empty"
T12_OUT="$(
  set -- status
  export PATH="$FP/bin:$PATH" CELL_HOME="$FP/home" ENV_FILE="$FP/keys.env" O="$FP/o" \
         REPO="$FP/repo" OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$FP/untracked" \
         HARNESS_REPO="$AI" HARNESS_FETCH=0 HARNESS_PIN_DIR="$FP/pin-empty"
  . "$SUP" >/dev/null 2>&1
  HARNESS_PIN_FILE=""
  harness_apply 2>&1
)"
T12_RC=$?
[ "$T12_RC" -ne 0 ] && grep -qF "HARNESS_PIN_FILE is empty" <<<"$T12_OUT" && [ -z "$(ls -A "$FP/pin-empty" 2>/dev/null)" ] \
  && ok "harness_apply refuses empty HARNESS_PIN_FILE before worktree creation (rc=$T12_RC)" \
  || bad "harness_apply mishandled empty HARNESS_PIN_FILE (rc=$T12_RC): $T12_OUT"

# ── #5146: seed mirrors the declared depth-1 surface and refreshes .harness-provenance ────────────
say_case "T5146 seed mirrors the declared depth-1 surface and refreshes .harness-provenance"
S5146="$T/t5146-sup-repo"; O5146="$T/t5146-sup-o"; H5146="$T/t5146-sup-home"
mkdir -p "$S5146/scripts/orchestrator-harness" "$S5146/retired" "$O5146" "$H5146" "$T/t5146-sup-pin"
git init -q "$S5146" >/dev/null 2>&1
if [ "$(git -C "$S5146" symbolic-ref --short HEAD 2>/dev/null || true)" != main ]; then git -C "$S5146" symbolic-ref HEAD refs/heads/main; fi
git -C "$S5146" config user.email test@test.local; git -C "$S5146" config user.name test
git -C "$S5146" config commit.gpgsign false
cp "$HERE/orchestrator-harness/harness-provenance.sh" "$S5146/scripts/orchestrator-harness/harness-provenance.sh"
chmod +x "$S5146/scripts/orchestrator-harness/harness-provenance.sh"
printf '#!/bin/bash\necho new orch\n' > "$S5146/scripts/orchestrator-harness/orch-loop.sh"; chmod +x "$S5146/scripts/orchestrator-harness/orch-loop.sh"
printf '#!/usr/bin/env python3\nprint("red")\n' > "$S5146/scripts/orchestrator-harness/red-triage.py"
printf 'export const helper = 1\n' > "$S5146/scripts/orchestrator-harness/helper.mjs"
printf '#!/bin/bash\nexit 0\n' > "$S5146/scripts/orchestrator-harness/gh-app-token"; chmod +x "$S5146/scripts/orchestrator-harness/gh-app-token"
printf '#!/bin/bash\necho retired\n' > "$S5146/scripts/orchestrator-harness/retired-old.sh"
printf 'doc\n' > "$S5146/scripts/orchestrator-harness/README.md"
git -C "$S5146" add -A >/dev/null 2>&1
git -C "$S5146" commit -q -m "seed surface" >/dev/null 2>&1
SHA5146="$(git -C "$S5146" rev-parse HEAD)"
printf 'old orch\n' > "$O5146/orch-loop.sh"
printf 'retired python extra\n' > "$O5146/pr-doctor.py"
printf 'local note\n' > "$O5146/notes.txt"
: > "$T/t5146-sup-keys.env"
A5146_OUT="$(PATH="$T/bin:$PATH" CELL_HOME="$H5146" ENV_FILE="$T/t5146-sup-keys.env" SESSION="t5146-sup-$$" \
  O="$O5146" REPO="$AI" OR="daniel-ospina/agent-infra" SCOPE=own \
  HARNESS="$S5146/scripts/orchestrator-harness" HARNESS_REPO="$S5146" HARNESS_REF=main HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$T/t5146-sup-pin" HARNESS_PIN_FILE="$T/t5146-sup-path" \
  bash "$SUP" apply 2>&1)"; A5146_RC=$?
[ "$A5146_RC" -eq 0 ] && ok "T5146: plain apply seeds from the pin tree (rc=0)" || bad "T5146: apply failed rc=$A5146_RC: $A5146_OUT"
[ -f "$O5146/red-triage.py" ] && ok "T5146: a NEW shipped .py driver is seeded into \$O" || bad "T5146: red-triage.py was not seeded"
[ -f "$O5146/helper.mjs" ] && ok "T5146: a NEW shipped .mjs file is seeded into \$O" || bad "T5146: helper.mjs was not seeded"
[ -f "$O5146/gh-app-token" ] && [ -x "$O5146/gh-app-token" ] && ok "T5146: extensionless gh-app-token is seeded executable" || bad "T5146: gh-app-token missing/non-exec"
[ ! -e "$O5146/pr-doctor.py" ] && ok "T5146: a RETIRED .py extra is mirrored away from \$O" || bad "T5146: stale pr-doctor.py survived the seed"
[ -f "$O5146/notes.txt" ] && ok "T5146: an undeclared local extra is KEPT (nothing local is deleted)" || bad "T5146: local notes.txt was deleted"
[ -f "$O5146/.harness-provenance" ] && ok "T5146: .harness-provenance is written by the seed" || bad "T5146: .harness-provenance missing after seed"
[ "$(sed -n 's/^commit=//p' "$O5146/.harness-provenance" 2>/dev/null | sed -n '1p')" = "$SHA5146" ] \
  && ok "T5146: the provenance record names the seeded commit" \
  || bad "T5146: provenance commit is '$(sed -n 's/^commit=//p' "$O5146/.harness-provenance" 2>/dev/null | sed -n '1p')', want $SHA5146"
grep -q '  red-triage.py$' "$O5146/.harness-provenance" 2>/dev/null \
  && ok "T5146: the provenance manifest names the newly seeded files" \
  || bad "T5146: provenance manifest omits red-triage.py"
[ "$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$O5146/.agent-infra-stamp.json" 2>/dev/null | sed -n '1p')" = "$SHA5146" ] \
  && ok "T5146: the legacy stamp agrees with the provenance record" \
  || bad "T5146: legacy stamp disagrees with provenance"
A5146_DRIFT="$(HOME="$H5146" CELL_HOME="" HARNESS_PIN_FILE="" HARNESS_PIN="" HARNESS_PIN_DIR="" \
  O="$O5146" bash "$HERE/orchestrator-harness/check-deployed-drift.sh" --o "$O5146" --repo "$S5146" \
  --ref main --rel scripts/orchestrator-harness --no-fetch 2>&1)"; A5146_DRC=$?
[ "$A5146_DRC" -eq 0 ] && case "$A5146_DRIFT" in *"harness=current"*) true ;; *) false ;; esac \
  && ok "T5146: check-deployed-drift grades the seeded \$O clean (harness=current)" \
  || bad "T5146: seeded \$O still drifted (rc=$A5146_DRC): $A5146_DRIFT"
# seed-check: the same provenance gate the convergence leg calls (0 safe / 1 edit / 2 unknown).
SC5146_RUN() { # <o-dir> -> SC5146_RC/SC5146_OUT
  SC5146_OUT="$(PATH="$T/bin:$PATH" CELL_HOME="$H5146" ENV_FILE="$T/t5146-sup-keys.env" O="$1" REPO="$AI" \
    OR="daniel-ospina/agent-infra" SCOPE=own HARNESS="$S5146/scripts/orchestrator-harness" \
    HARNESS_REPO="$S5146" HARNESS_REF=main HARNESS_FETCH=0 \
    HARNESS_PIN_DIR="$T/t5146-sup-pin" HARNESS_PIN_FILE="$T/t5146-sup-path" bash "$SUP" seed-check 2>&1)"; SC5146_RC=$?
}
SC5146_RUN "$O5146"
[ "$SC5146_RC" -eq 0 ] && ok "T5146: seed-check on the seeded \$O is safe (rc=0)" || bad "T5146: seed-check refused a clean seeded \$O: $SC5146_OUT"
# A non-write-set source file (README.md) changed upstream must NOT read as an edit and block the
# seed — the check gets the SAME skip list the seed writes with.
printf 'doc changed upstream\n' > "$S5146/scripts/orchestrator-harness/README.md"
printf 'old readme in O\n' > "$O5146/README.md"
SC5146_RUN "$O5146"
[ "$SC5146_RC" -eq 0 ] && ok "T5146: seed-check skips non-write-set files (README.md changed upstream is not an edit)" \
  || bad "T5146: seed-check flagged a README.md the seed never writes (rc=$SC5146_RC): $SC5146_OUT"
printf '#!/usr/bin/env python3\nprint("hand edit")\n' >> "$O5146/red-triage.py"
SC5146_RUN "$O5146"
[ "$SC5146_RC" -eq 1 ] && case "$SC5146_OUT" in *UNCOMMITTED-EDIT*) true ;; *) false ;; esac \
  && ok "T5146: seed-check flags a hand edit in \$O (rc=1)" || bad "T5146: seed-check missed a hand edit (rc=$SC5146_RC): $SC5146_OUT"
cp "$S5146/scripts/orchestrator-harness/red-triage.py" "$O5146/red-triage.py"
# Stamp-only $O (the pre-#5146 cell shape: apply wrote only the stamp, no .harness-provenance).
O5146S="$T/t5146-sup-stamponly"; mkdir -p "$O5146S"
for _f5146 in "$S5146/scripts/orchestrator-harness"/*; do
  case "${_f5146##*/}" in *.sh|*.py|*.mjs|gh-app-token) cp "$_f5146" "$O5146S/" ;; esac
done
P5146S="$( ( cd "$O5146S" && for f in *.sh; do [ -f "$f" ] && sha256sum "$f"; done ) | sha256sum | awk '{print $1}' )"
printf '{"commit":"%s","payloadSha256":"%s","agentInfraDirty":false}\n' "$SHA5146" "$P5146S" > "$O5146S/.agent-infra-stamp.json"
SC5146_RUN "$O5146S"
[ "$SC5146_RC" -eq 0 ] && case "$SC5146_OUT" in *"legacy stamp payload matches"*) true ;; *) false ;; esac \
  && ok "T5146: seed-check accepts a stamp-only \$O whose payload matches the legacy stamp" \
  || bad "T5146: seed-check refused a valid stamp-only \$O (rc=$SC5146_RC): $SC5146_OUT"
printf '# tampered\n' >> "$O5146S/orch-loop.sh"
SC5146_RUN "$O5146S"
[ "$SC5146_RC" -eq 1 ] && ok "T5146: seed-check rejects a stamp-only \$O whose payload no longer matches" \
  || bad "T5146: seed-check missed a stamp-only payload mismatch (rc=$SC5146_RC): $SC5146_OUT"
# No record at all: cannot verify (rc=2), and a .py-only $O is NOT silently treated as empty.
O5146N="$T/t5146-sup-norecord"; mkdir -p "$O5146N"; printf 'x\n' > "$O5146N/lone.py"
SC5146_RUN "$O5146N"
[ "$SC5146_RC" -eq 2 ] && ok "T5146: seed-check returns UNKNOWN (rc=2) for a record-less .py-only \$O" \
  || bad "T5146: seed-check treated a record-less .py-only \$O as safe (rc=$SC5146_RC): $SC5146_OUT"
# A record-less $O carrying only a nested declared shim is NOT empty either.
O5146N2="$T/t5146-sup-norecord2"; mkdir -p "$O5146N2/gh-rest"; printf '#!/bin/bash\n' > "$O5146N2/gh-rest/gh"
SC5146_RUN "$O5146N2"
[ "$SC5146_RC" -eq 2 ] && ok "T5146: seed-check sees a nested-gh only \$O as non-empty (rc=2)" \
  || bad "T5146: seed-check treated a nested-gh only \$O as empty (rc=$SC5146_RC): $SC5146_OUT"
# Stamp-only: a tampered non-.sh declared file must be caught even though payloadSha256 covers *.sh.
cp "$S5146/scripts/orchestrator-harness/orch-loop.sh" "$O5146S/orch-loop.sh"
printf '# tampered py\n' >> "$O5146S/red-triage.py"
SC5146_RUN "$O5146S"
[ "$SC5146_RC" -eq 1 ] && ok "T5146: seed-check rejects a tampered stamp-only .py file (payload covers *.sh only)" \
  || bad "T5146: seed-check missed a stamp-only .py edit (rc=$SC5146_RC): $SC5146_OUT"
# Provenance-recorded retired file: safe deletion when its live hash matches the record; a hand edit
# to that retired file makes seed-check refuse (the mirror loop would delete it).
S5146R="$T/t5146-retire-repo"; O5146R="$T/t5146-retire-o"; R5146H="$T/t5146-retire-home"
mkdir -p "$S5146R/scripts/orchestrator-harness" "$O5146R" "$R5146H"
git init -q "$S5146R" >/dev/null 2>&1; git -C "$S5146R" symbolic-ref HEAD refs/heads/main
git -C "$S5146R" config user.email test@test.local; git -C "$S5146R" config user.name test; git -C "$S5146R" config commit.gpgsign false
cp "$HERE/orchestrator-harness/harness-provenance.sh" "$S5146R/scripts/orchestrator-harness/harness-provenance.sh"
chmod +x "$S5146R/scripts/orchestrator-harness/harness-provenance.sh"
printf '#!/bin/bash\necho loop\n' > "$S5146R/scripts/orchestrator-harness/orch-loop.sh"
printf '#!/bin/bash\necho retired\n' > "$S5146R/scripts/orchestrator-harness/retired-tool.sh"
git -C "$S5146R" add -A >/dev/null 2>&1; git -C "$S5146R" commit -q -m seed >/dev/null 2>&1
R5146_SHA="$(git -C "$S5146R" rev-parse HEAD)"
RET5146_OUT="$(PATH="$T/bin:$PATH" CELL_HOME="$R5146H" ENV_FILE="$T/t5146-sup-keys.env" SESSION="t5146-ret-$$" \
  O="$O5146R" REPO="$AI" OR="daniel-ospina/agent-infra" SCOPE=own \
  HARNESS="$S5146R/scripts/orchestrator-harness" HARNESS_REPO="$S5146R" HARNESS_REF=main HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$T/t5146-ret-pin" HARNESS_PIN_FILE="$T/t5146-ret-path" bash "$SUP" apply 2>&1)"
[ $? -eq 0 ] && ok "T5146: retire fixture seeded cleanly" || bad "T5146: retire fixture apply failed: $RET5146_OUT"
rm -f "$S5146R/scripts/orchestrator-harness/retired-tool.sh"
SC5146_RET_OUT="$(PATH="$T/bin:$PATH" CELL_HOME="$R5146H" ENV_FILE="$T/t5146-sup-keys.env" O="$O5146R" REPO="$AI" \
  HARNESS="$S5146R/scripts/orchestrator-harness" HARNESS_REPO="$S5146R" HARNESS_REF=main HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$T/t5146-ret-pin" HARNESS_PIN_FILE="$T/t5146-ret-path" bash "$SUP" seed-check 2>&1)"; SC5146_RET_RC=$?
[ "$SC5146_RET_RC" -eq 0 ] && ok "T5146: seed-check allows deleting a recorded retired file (hash matches)" \
  || bad "T5146: seed-check refused safe deletion of recorded retired file (rc=$SC5146_RET_RC): $SC5146_RET_OUT"
printf '# hand edit on retired file\n' >> "$O5146R/retired-tool.sh"
SC5146_RET_OUT="$(PATH="$T/bin:$PATH" CELL_HOME="$R5146H" ENV_FILE="$T/t5146-sup-keys.env" O="$O5146R" REPO="$AI" \
  HARNESS="$S5146R/scripts/orchestrator-harness" HARNESS_REPO="$S5146R" HARNESS_REF=main HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$T/t5146-ret-pin" HARNESS_PIN_FILE="$T/t5146-ret-path" bash "$SUP" seed-check 2>&1)"; SC5146_RET_RC=$?
[ "$SC5146_RET_RC" -eq 1 ] && ok "T5146: seed-check refuses deleting a hand-edited retired file (rc=1)" \
  || bad "T5146: seed-check allowed deleting a hand-edited retired file (rc=$SC5146_RET_RC): $SC5146_RET_OUT"
# Provenance write failure must fail closed BEFORE the legacy stamp changes (ordering guard).
S5146F="$T/t5146-provfail-repo"; O5146F="$T/t5146-provfail-o"; F5146H="$T/t5146-provfail-home"
mkdir -p "$S5146F/scripts/orchestrator-harness" "$O5146F" "$F5146H"
git init -q "$S5146F" >/dev/null 2>&1; git -C "$S5146F" symbolic-ref HEAD refs/heads/main
git -C "$S5146F" config user.email test@test.local; git -C "$S5146F" config user.name test; git -C "$S5146F" config commit.gpgsign false
printf '#!/usr/bin/env bash\nif [ "${1:-}" = write ]; then echo "simulated provenance write failure" >&2; exit 1; fi\nexit 0\n' > "$S5146F/scripts/orchestrator-harness/harness-provenance.sh"
chmod +x "$S5146F/scripts/orchestrator-harness/harness-provenance.sh"
printf '#!/bin/bash\necho loop\n' > "$S5146F/scripts/orchestrator-harness/orch-loop.sh"
git -C "$S5146F" add -A >/dev/null 2>&1; git -C "$S5146F" commit -q -m seed >/dev/null 2>&1
printf 'version=1\ncommit=oldcommit\n' > "$O5146F/.harness-provenance"
printf '{"commit":"oldcommit","payloadSha256":"old"}\n' > "$O5146F/.agent-infra-stamp.json"
PF5146_OUT="$(PATH="$T/bin:$PATH" CELL_HOME="$F5146H" ENV_FILE="$T/t5146-sup-keys.env" SESSION="t5146-pf-$$" \
  O="$O5146F" REPO="$AI" OR="daniel-ospina/agent-infra" SCOPE=own \
  HARNESS="$S5146F/scripts/orchestrator-harness" HARNESS_REPO="$S5146F" HARNESS_REF=main HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$T/t5146-pf-pin" HARNESS_PIN_FILE="$T/t5146-pf-path" bash "$SUP" apply 2>&1)"; PF5146_RC=$?
[ "$PF5146_RC" -ne 0 ] && case "$PF5146_OUT" in *"could NOT be written"*) true ;; *) false ;; esac \
  && ok "T5146: a provenance write failure fails the apply loudly" \
  || bad "T5146: provenance write failure did not fail apply (rc=$PF5146_RC): $PF5146_OUT"
[ "$(sed -n 's/.*"commit": *"\([^"]*\)".*/\1/p' "$O5146F/.agent-infra-stamp.json" 2>/dev/null | sed -n '1p')" = oldcommit ] \
  && ok "T5146: …and the stamp is NOT advanced before the preferred provenance record (ordering guard)" \
  || bad "T5146: stamp changed despite provenance write failure"

# ── #5146: prune --pins-only reclaims superseded pins and touches NO caches/venvs ────────────────
say_case "T5146 prune --pins-only reclaims old pins and leaves caches/venvs untouched"
printf 'v2\n' >> "$S5146/scripts/orchestrator-harness/README.md"
git -C "$S5146" add -A >/dev/null 2>&1; git -C "$S5146" commit -q -m "second" >/dev/null 2>&1
NEW5146="$(git -C "$S5146" rev-parse HEAD)"
PR5146="$T/t5146-pr"; mkdir -p "$PR5146/root/${SHA5146:0:12}/scripts/orchestrator-harness" "$PR5146/root/${NEW5146:0:12}/scripts/orchestrator-harness"
printf '%s\n' "$PR5146/root/${NEW5146:0:12}/scripts/orchestrator-harness" > "$PR5146/pinfile"
mkdir -p "$S5146/node_modules" "$S5146/.venv"; printf 'keep me\n' > "$S5146/node_modules/sentinel"; printf 'keep venv\n' > "$S5146/.venv/sentinel"
PR5146_OUT="$(CELL_HOME="$H5146" ENV_FILE="$T/t5146-sup-keys.env" SESSION="t5146-pr-$$" O="$O5146" REPO="$S5146" \
  HARNESS="$S5146/scripts/orchestrator-harness" HARNESS_REPO="$S5146" HARNESS_REF=main HARNESS_FETCH=0 \
  HARNESS_PIN_DIR="$PR5146/root" HARNESS_PIN_FILE="$PR5146/pinfile" \
  bash "$SUP" prune --pins-only 2>&1)"; PR5146_RC=$?
[ "$PR5146_RC" -eq 0 ] && ok "T5146: prune --pins-only exits 0" || bad "T5146: prune --pins-only failed rc=$PR5146_RC: $PR5146_OUT"
[ ! -d "$PR5146/root/${SHA5146:0:12}" ] && ok "T5146: the superseded pin child was reclaimed" || bad "T5146: old pin child survived --pins-only"
[ -d "$PR5146/root/${NEW5146:0:12}" ] && ok "T5146: the active pin child is PRESERVED" || bad "T5146: active pin child was reclaimed"
[ -f "$S5146/node_modules/sentinel" ] && [ -f "$S5146/.venv/sentinel" ] \
  && ok "T5146: --pins-only touched NO caches or lane venvs" || bad "T5146: --pins-only swept caches/venvs"
case "$PR5146_OUT" in *"caches, lane venvs and scratch were NOT touched"*) ok "T5146: --pins-only says what it did not touch" ;; \
  *) bad "T5146: --pins-only did not report its scope: $PR5146_OUT" ;; esac
CELL_HOME="$H5146" ENV_FILE="$T/t5146-sup-keys.env" O="$O5146" REPO="$S5146" HARNESS="$S5146/scripts/orchestrator-harness" \
  HARNESS_REPO="$S5146" HARNESS_PIN_DIR="$PR5146/root" HARNESS_PIN_FILE="$PR5146/pinfile" \
  bash "$SUP" prune --pins-only --caches >/dev/null 2>&1; PR5146_BAD=$?
[ "$PR5146_BAD" -ne 0 ] && ok "T5146: --pins-only refuses to combine with --caches" || bad "T5146: --pins-only accepted --caches"

echo "── Summary ───────────────────────────────────────────────────────"
echo "  PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || { echo "  ❌ FAILURES — fix and re-run"; exit 1; }
echo "  ✅ all checks passed"
exit 0
