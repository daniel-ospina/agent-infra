#!/bin/bash
# launchd-controller.sh — the launchd ENTRY POINT for the orchestrator: it supervises the controller
# as a tmux session, and BLOCKS while that session lives so `KeepAlive` is real supervision.
#
# It is what the plist's `ProgramArguments` follows on a macOS box. Since agent-infra#3309 the plist
# execs the STABLE stub `$O/orch-pin-exec.sh`, which resolves the pin's entrypoint (this file when the
# pin carries it, else `orch-loop.sh`) on every tick — a fresh render no longer names this path
# directly, because the hash-named pin tree is garbage-collected as the pin advances and launchd reads
# `ProgramArguments` once at bootstrap. The INSTALLED plist on the Mac that carried this defect still
# points here (`/bin/bash $O/launchd-controller.sh`); the stub is the shape that replaces it, and this
# file remains the only place that knows how a Mac starts a controller. It is shipped from HERE
# (`scripts/orchestrator-harness/`). ⛔ SO ON A FRESH `install.sh` RENDER THIS FILE IS INSTALLED AND
# SELECTED — through the stub, not by being named in the plist.
#
# ⛔ WHY THIS FILE IS IN THE REPO AT ALL (agent-infra#2098, the live-only-overlay class).
# It lived ONLY in `~/orchestrator` on the Mac for weeks: `git grep -l launchd-controller` found
# nothing but two `docs/ops/*.md` paragraphs. That is the same class that already reverted other
# fixes once (#2020), and it is a *silent* one: `deploy-harness.sh` mirrors this directory from the
# repo, so a redeploy installs whatever main carries and the job's own ProgramArguments goes back to
# whatever that is; and `check-deployed-drift.sh` compares only files the repo ships, so it could not
# say "the job's entry point is missing" — it could only call the hand-placed copy "present in $O but
# NOT shipped by the repo". A file a deploy does not know about is a file that will be re-broken.
# Shipping it here is what makes its bytes knowable and its absence a reported DRIFT (both
# directions are pinned: shipped-but-missing, and present-but-unshipped).
#
# ⛔ WHY THE CONTROLLER RUNS INSIDE TMUX — macOS TCC, measured 2026-10-18 on the Mac.
# The product checkout lives under ~/Documents, which TCC protects. A launchd-born `/bin/bash` cannot
# read the tree at all — and the denial is on the CONTENT, not merely on the job's cwd, so "give it a
# better WorkingDirectory" does not fix it:
#
#   launchd job /bin/bash  -> head -c 12 ~/Documents/GitHub/tortoise/pyproject.toml : EPERM
#   launchd job tmux       -> [project]                                             : OK
#   fresh `tmux -L sock`   -> [project]                                             : OK
#
# `cd` into the repo SUCCEEDS and every read inside it still fails; `git` then dies with `Unable to
# read current working directory: Operation not permitted`, `_claim_commit` returns "", and EVERY
# candidate is refused with the misleading `could not build claim commit` while `gh` reads (cwd-blind)
# look healthy and `launchctl print` says `running`. The Full Disk Access grant on this class of box
# is attached to the **tmux binary**, so a process forked by a tmux server inherits it whatever
# launched that server — that is why running the controller as a tmux pane command is the fix.
#
# ⛔ THE SESSION NAME MUST NOT COLLIDE WITH THE LANE PREFIXES. `orch-loop.sh` counts concurrency with
# `tmux ls | grep -c '^lane-'` / '^fix-' / '^merge-' and reaps with '^(merge|lane|fix)-'.
# `orch-controller` matches none of them, so it can never be counted as a lane or reaped as one. The
# `lane-*|fix-*|merge-*` refusal below makes that a checked property instead of a comment.
#
# ⛔ THE JOB'S `WorkingDirectory` MUST NOT BE THE REPO. A launchd job started with a TCC-denied cwd
# cannot even `getcwd()` (bash: `getcwd: cannot access parent directories: Operation not permitted`),
# which breaks python3 (`PermissionError`) and therefore the refresh's reap pass — that is how one
# candidate queue froze for six hours while reporting `queue=READ(237)(6h)`. `$O` is outside the
# protected tree, so the job's `WorkingDirectory` must be `$O` — and NOTE that main's template does
# not render that key at all (a launchd job with no WorkingDirectory inherits `/`, the #1996 class);
# PR #2020 adds it, and this file is correct either way because it never assumes a cwd.
#
# ⛔ `-A` IS NOT AN IDEMPOTENT NO-OP WHEN THERE IS NO TERMINAL — THE 7,633-LAUNCH DEFECT.
# The entry point used to be one line:
#
#     "$TMUX_BIN" new-session -A -d -s "$S" "exec /bin/bash '$O/orch-loop.sh'" || exit $?
#
# `-A` is documented as "makes new-session behave like attach-session if session-name already
# exists" (tmux(1)). ATTACHING NEEDS A CLIENT, and a launchd job has no terminal, so on every
# KeepAlive kick with the controller session already present tmux printed
#     open terminal failed: not a terminal
# and exited 1 — `|| exit $?` then turned every relaunch into an immediate failure. Measured
# 2026-10-23 15:08Z on the Mac: `launchctl print` reported the job `state=failing` with `runs=8107`,
# and `~/orchestrator/logs/launchd.err` was 616,522 bytes, mtime LIVE, repeating that one line every
# ~10 s (the supervisor had been failing this way for 7,633 launches). It reproduced exactly:
# `has-session -t =orch-controller` returned 0 (the session exists) while that same line returned 1,
# and the identical command with a CLEAN env and NO existing session returned 0 — which is why this
# looked environmental for weeks. It reproduces on Linux/tmux 3.4 too, so `launchd-controller.test.sh`
# pins it (case C is a positive control: the OLD form must still fail there).
#
# THE FIX IS TO BRANCH ON `has-session` INSTEAD OF `-A`, which enforces `-A`'s documented purpose —
# "succeed and do nothing when the session already exists … can never start a SECOND controller" —
# by a guard rather than by an attach path that cannot work. And the wait loop is OUTSIDE the guard on
# purpose: whether this process created the session or found it, this process stays as its supervisor
# until it ends, so `KeepAlive` supervises the CONTROLLER rather than a one-shot launcher that exits
# immediately after starting one.
#
# ⛔ THE PANE DOES NOT INHERIT THIS JOB'S ENVIRONMENT, SO IT IS FORWARDED EXPLICITLY.
# tmux gives a NEW session the SERVER's environment, not the client's (measured 2026-10-18, tmux 3.8,
# isolated socket: a variable present only in the creating client does not cross). When the server was
# born from an operator's terminal — the normal case on a box whose lanes are attached by hand — the
# controller pane starts with NO `REPO`, `orch-loop.sh` refuses that by design (`FATAL REPO is not
# set`, exit 78), the session dies, and KeepAlive restarts the job: a silent restart loop that reads
# exactly like an idle box. So every name the plist renders under `EnvironmentVariables` is passed on
# the command line (`new-session -e` needs tmux >= 3.2; the command line works everywhere).
# ⛔ THE LIST MUST EQUAL THE PLIST'S KEY SET, and that is TESTED, not promised: a key rendered into
# the job but not forwarded here is a limit `install.sh` validates and the loop silently uses its
# DEFAULT for (a pinned `MAX_RED_FIX_TRIES=0` becoming 2, a widened `MERGE_PRIORITY_MAX_AGE_MIN`
# silently narrowing). `launchd-controller.test.sh` derives both sides and asserts set equality.
#
# ⛔ KNOWN RESIDUAL — A SUPERVISED RESTART DOES NOT REPLACE A LIVE SESSION. Because the guard is a
# no-op when the session exists, a job restart (`launchctl kickstart -k`, `install.sh --restart`)
# re-attaches a supervisor to the session that is already running, so a CHANGED value in the plist
# (a new `MAX_LANES`) is not applied until the controller ends by itself. That is deliberately the
# minimal behaviour — the alternative (kill the session on every job start) churns a healthy
# controller — but it must be said, not discovered. To apply a config change NOW, end the session
# first, then let KeepAlive rebuild it:
#     tmux kill-session -t =orch-controller     # the controller exits, .orch.lock is released
# (PR #2020 solves the same restart-race in the other direction by replacing the session; whichever
# of the two lands, the file must be ONE — see #2020's review.)

set -u

# The restart-rate floor, in seconds (see the comment where it is applied). It is a variable so a
# test can drive it — `launchd-controller.test.sh` sets 0 to stay fast AND sets 2 to prove the floor
# is real. A non-numeric value is refused rather than silently arithmetic-erroring at exit time.
RESTART_FLOOR="${CONTROLLER_RESTART_FLOOR:-15}"
case "$RESTART_FLOOR" in ''|*[!0-9]*) printf 'launchd-controller: CONTROLLER_RESTART_FLOOR must be a non-negative integer, got %s\n' "$RESTART_FLOOR" >&2; exit 78 ;; esac

# ⛔ NO MACHINE-SPECIFIC PATHS. `O` is the same expression every other entry point uses —
# `$HOME/orchestrator`, exactly as install.sh and orch-loop.sh default it — not one developer's
# absolute home. A lifted `O=/Users/<someone>/orchestrator` works on the box it was copied from and
# nowhere else: it reads a candidates.txt that does not exist, which is indistinguishable from an
# empty backlog, so the controller reports health over a queue it never opened (#2094).
O="${O:-$HOME/orchestrator}"
S="${CONTROLLER_SESSION:-orch-controller}"

_lc_err() { printf 'launchd-controller: %s\n' "$*" >&2; }

# Re-exec with a distinct argument while waiting. Launchd keeps the same PID,
# and harness-up can see the phase without relying on a log or a status file.
if [ "${1:-}" = "--wait-for-singleton" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/controller-state.sh" || exit 75
  lock="${ORC_STATE_DIR:-$O}/.orch.lock"
  while kill -0 "$LOOP_HOLDER_PID" 2>/dev/null &&
        [ "$(orc_lock_pid "$lock")" = "$LOOP_HOLDER_PID" ] &&
        [ "$(orc_mtime "$lock")" = "$LOOP_LOCK_EPOCH" ]; do
    age_rc=0
    orc_began_after "$LOOP_HOLDER_PID" "$LOOP_LOCK_EPOCH" || age_rc=$?
    [ "$age_rc" = 1 ] || break
    sleep 5
  done
  exit 75
fi

# A session name that matches a lane prefix would be counted and reaped as a LANE by orch-loop.sh.
case "$S" in
  lane-*|fix-*|merge-*)
    _lc_err "refusing session name '$S' — it matches a lane prefix (lane-/fix-/merge-), so orch-loop.sh would count it as a worker and may reap it"
    exit 78 ;;
esac

# tmux is RESOLVED, not assumed at one Apple-Silicon path. `/opt/homebrew/bin` is Homebrew on arm64
# and `/usr/local/bin` on Intel, and either can be absent or elsewhere. A hardcoded miss exits 78 on a
# box where tmux IS installed — a refusal that names the wrong cause.
TMUX_BIN="${TMUX_BIN:-}"
if [ -z "$TMUX_BIN" ]; then
  for _c in "$(command -v tmux 2>/dev/null)" /opt/homebrew/bin/tmux /usr/local/bin/tmux; do
    if [ -n "$_c" ] && [ -x "$_c" ]; then TMUX_BIN="$_c"; break; fi
  done
fi
[ -n "$TMUX_BIN" ] && [ -x "$TMUX_BIN" ] \
  || { _lc_err "tmux not found (looked on PATH, /opt/homebrew/bin, /usr/local/bin) — set TMUX_BIN"; exit 78; }

# shq — POSIX single-quote a word for the `sh -c` string tmux runs. `'\''` escaping is POSIX for
# every byte; bash's `printf %q` emits `$'…'`, which is NOT a quoting form in POSIX sh, so on a
# dash-based box that quoting is LOST and the remainder re-parsed as commands (#1988's class).
# ⛔ IT IS A DELIBERATE TWIN of `orch-loop.sh`'s `shq()`, not a copy that should have been sourced:
# sourcing that file would EXECUTE the controller, which is the thing this file is here to launch.
_shq() { local s="${1:-}" q="'"; printf "'%s'" "${s//$q/$q\\$q$q}"; }

# ⛔ THE WITNESS MUST BE BOUND TO THIS ATTEMPT (fresh-context review of #3846, P1 — reproduced by
# reading the writers). `orch-loop.log` is APPEND-ONLY and never rotated or truncated (every writer
# uses `>>`; nothing under `scripts/` truncates it), so a `[singleton]` line from an EARLIER refusal
# stays in the file for the life of the state dir. An unbounded `grep` therefore reported "refused"
# for every later early death — a half-synced `$O` (exit 78), missing worker scripts (78), `REPO`
# unset (78) — i.e. a DEAD controller described as a correct refusal, with the instruction not to
# touch the lock. That is the same false-PASS class as the silent `exit 0` this PR removes, mirrored.
# So the byte offset is captured IMMEDIATELY BEFORE `new-session` and only the bytes THIS attempt
# appended are searched. No marker file to leak, no `#{pane_dead_status}` tmux-version dependency.
# ⛔ THE WITNESS LIVES IN THE STATE DIR, AND THE STATE DIR IS NOT ALWAYS `O` (fresh-context review of
# #3846, P2). `orch-loop.sh` ranks `ORC_STATE_DIR` ABOVE `O` (`controller-state.sh:95-97`), so on an
# instance that names one the loop appends `[singleton]` to `<ORC_STATE_DIR>/logs/orch-loop.log` —
# while `$O` stays the SEEDED HARNESS ROOT this wrapper execs `$O/orch-loop.sh` from. Watching
# `$O/logs/…` then finds nothing, and every CORRECT refusal reads as `did not come up within 10s` /
# `died within 2s` → exit 69: precisely the false-crash framing the `[singleton]` witness exists to
# remove (`harness-up`'s REFUSED-SINGLETON row could then never fire). This is reachable TODAY for a
# hand-run (`ORC_STATE_DIR=/x bash launchd-controller.sh`), not only once the knob is plist-rendered.
# ⛔ `_LC_STATE` IS NOT A SECOND COPY OF `orc_state_pick` — it cannot disagree with it here. Ranks 3
# and 4 of that function are unreachable from this file: the wrapper ALWAYS hands the pane a non-empty
# `O` (line 117 defaults it, and `CONTROLLER_ENV` forwards it), so the loop always resolves at rank 2,
# `env:O`. The one way the wrapper's answer can differ is rank 1 — `ORC_STATE_DIR` — which is exactly
# the name compared here. `O` itself stays the LOOP's home: `[ -r "$O/orch-loop.sh" ]` below is
# deliberately unchanged, because that file lives in the harness root, not in the state dir.
_LC_STATE="${ORC_STATE_DIR:-$O}"
_LC_LOG="$_LC_STATE/logs/orch-loop.log"
_LC_OFFSET=0
# ⛔ WHETHER THE OFFSET ABOVE BELONGS TO **THIS** ATTEMPT. `_lc_mark_baseline` runs only where this
# process CREATES the session; when the session already existed (the guard attaches to nothing and goes
# straight to the supervisor) no baseline was taken, `_LC_OFFSET` is 0, and `_lc_refused` would then
# search the WHOLE append-only log — reading a refusal from some earlier attempt as this run's verdict.
# The post-supervisor arm below needs the same scoping the two early arms have, so the flag is set in
# exactly one place, beside the offset it describes.
_LC_WITNESS_SCOPED=0
_lc_mark_baseline() {
  _LC_OFFSET=0
  [ -f "$_LC_LOG" ] && _LC_OFFSET="$(wc -c < "$_LC_LOG" 2>/dev/null | tr -d '[:space:]')"
  case "${_LC_OFFSET:-}" in ''|*[!0-9]*) _LC_OFFSET=0 ;; esac
  _LC_WITNESS_SCOPED=1
  return 0
}
_lc_refused() {
  local _lc_tail=""
  [ -f "$_LC_LOG" ] || return 1
  _lc_tail="$(tail -c "+$(( _LC_OFFSET + 1 ))" "$_LC_LOG" 2>/dev/null)"
  grep -q '\[singleton\]' <<<"$_lc_tail"
}
# _lc_refusal_exit — say the refusal and exit 75. One copy, so the two early-death arms cannot drift
# into one that reports a refusal as a crash and one that does not.
_lc_refusal_exit() {
  # ⛔ THE REFUSAL'S OWN CODE IS PROPAGATED (74 UNJUDGED / 75 HELD). Opposite remedies: 75 says the
  # holder is the authority and the lock must be left alone; 74 says somebody has to look — either the
  # record could not be read or DATED (removing it is the remedy when nothing holds it), or a displaced
  # record could NOT be put back and is KEPT at a `.orch.lock.reclaim.<pid>` path beside an absent or
  # 0-byte lock, where `rm -f` is a no-op and the remedy is to `mv` it back. `orch-loop.sh` writes
  # `[singleton] rc=<n>` for exactly this reason — and names WHICH 74 shape it is, so this wrapper
  # does not have to guess. Collapsing the two here would undo the distinction the loop just made, and
  # `harness-up` would assert the 75 story on a 74 state.
  local _rc="" _tail=""
  [ -f "$_LC_LOG" ] && _tail="$(tail -c "+$(( _LC_OFFSET + 1 ))" "$_LC_LOG" 2>/dev/null)"
  _rc="$(printf '%s\n' "$_tail" | sed -n 's/.*\[singleton\] rc=\([0-9][0-9]*\).*/\1/p' | head -1)"
  _lc_err "'$S' controller REFUSED to start: this state dir already has a controller, or has a lock record that cannot be judged ([singleton] in $_LC_LOG names the holder and the reason) — propagating the loop's own refusal code so launchd and harness-up report a REFUSAL, not a crash"
  if [ "${_rc:-}" = "2" ]; then exit 74; fi
  # KeepAlive would immediately create another pane while the same holder is alive.
  # Watch the lock read-only and let launchd restart us once it can make progress.
  local lock="$_LC_STATE/.orch.lock" state_lib pid epoch age_rc=0
  state_lib="$(dirname "${BASH_SOURCE[0]}")/controller-state.sh"
  if [ -r "$state_lib" ]; then
    source "$state_lib"
    pid="$(orc_lock_pid "$lock")"
    epoch="$(orc_mtime "$lock")"
    if [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null && kill -0 "$pid" 2>/dev/null; then
      orc_began_after "$pid" "$epoch" || age_rc=$?
      if [ "$age_rc" = 1 ]; then
        LOOP_HOLDER_PID="$pid" LOOP_LOCK_EPOCH="$epoch" \
          exec /bin/bash "${BASH_SOURCE[0]}" --wait-for-singleton
      fi
    fi
  fi
  exit 75
}

# THE PLIST'S KEY SET, VERBATIM. Keep it equal to `EnvironmentVariables` in launchd.plist.template —
# `launchd-controller.test.sh` asserts that equality in both directions, so a key added to the
# template cannot silently fail to reach the controller.
CONTROLLER_ENV="PATH HOME OR REPO O ORC_STATE_DIR HARNESS_PIN HARNESS_PIN_FILE HARNESS_PIN_DIR HARNESS_REPO HARNESS_MATERIALISER SCOPE MAX_LOAD MAX_LANES MAX_REVIEW MERGE_PRIORITY_AT MERGE_PRIORITY_MAX_AGE_MIN FUNNEL_MAX_AGE_MIN MAX_FIX MAX_FIX_TRIES MAX_RED_FIX MAX_RED_FIX_TRIES MIN_SWAP_FREE MIN_MEM_FREE_MB MEM_MIN_AVAIL_MB MEM_LANE_RESERVE_MB MEM_SPAWN_RESERVE_LANES BATCH PRODUCT_FLOOR CYC UV_CACHE_DIR UV_LINK_MODE ORCH_ENTRY ORC_CONTROLLER_ORIGIN"
# ⛔ `ORC_STATE_DIR` IS FORWARDED BECAUSE THE WRAPPER ALREADY READS IT (fresh-context review of #3846,
# P2). `_LC_STATE` above resolves the singleton witness from it, and `README.md`'s row calls it
# "the way a launcher can name a state dir without impersonating the legacy variable" — so on the one
# surface the #2095 incident happened on, a value the operator renders into the plist was STRIPPED
# here before the pane saw it. That is the same presence-only-parity defect `ORC_CONTROLLER_ORIGIN` had
# one line up, and `launchd-controller.test.sh` case E is what made both visible. Omitting it here is
# strictly worse than omitting a ceiling: a MAX_LOAD that does not arrive is labelled `env` on `[cap]`,
# while a state dir that does not arrive is a controller writing production's queue (the incident).
# `launchd.plist.template` renders the key EMPTY, and an empty value is a MEANING: `orc_state_pick`
# tests `[ -n "${ORC_STATE_DIR:-}" ]`, so empty resolves at rank 2 exactly like today.
# ⛔ `ORC_CONTROLLER_ORIGIN` (#2095) is the same parity one line over, and it was added to the plist
# WITHOUT being added here — which `launchd-controller.test.sh` case E caught at the exact moment it
# would have shipped (a red in a file the change never opened). The key is what makes a `[cap]` line
# able to say `max_load_src=plist(launchd)` instead of `env`: the pane is started as
# `tmux new-session … /usr/bin/env $ENV_PREFIX /bin/bash <loop>`, so it sees the tmux SERVER's
# environment plus this whitelist — not the plist's. Absent here, the one datum the change exists to
# add was non-deterministic on the Mac (present on a cold server, absent on a long-lived one).
# ⛔ THE THREE MEM_* KEYS ARE FORWARDED, AND THEY WERE NOT (#2387). `launchd.plist.template` renders
# `MEM_MIN_AVAIL_MB`, `MEM_LANE_RESERVE_MB` and `MEM_SPAWN_RESERVE_LANES` — the spawn gate's memory floor
# and the two factors it is derived from — and this list did not carry them, so the pane never received
# what the plist rendered and the floor fell back to whatever the loop's own default happened to be. That
# is the "a rendered-but-dropped limit reverts to the loop's default without a word" failure this
# variable's own section E exists to catch: the artifact states a limit, the process below it does not
# have it, and neither says so. `install.sh:148` DERIVES MEM_MIN_AVAIL_MB from the other two when it is
# unset, so dropping the pair while keeping the derived value would have been the same defect inverted.

# ⛔ `ORCH_ENTRY` IS HERE BECAUSE THE TEMPLATE RENDERS IT — AND FOR THE SHADOWING HALF, NOT BECAUSE
# THE PANE RE-RESOLVES (`#3243` review cycle-2 F3; the rationale was corrected after a review of #3333
# measured the original claim FALSE). What is true:
#   • The deciding hop is launchd → `orch-pin-exec.sh`, which reads `ORCH_ENTRY` from ITS OWN environment
#     and is the ONLY reader in the tree. That hop is `install.sh:render` plus the stub, both UPSTREAM of
#     this list — this list does not select a controller, and nothing in the pane re-runs the stub.
#   • The forwarding is still REQUIRED, for two reasons that are not that one. (1) `launchd-controller.test.sh`
#     case E asserts this list EQUALS the template's `EnvironmentVariables` in both directions, so a key the
#     plist renders and this list omits reddens that arm — and the repair direction is always this list,
#     never the template (the #3108 lesson below: a key dropped here is delivered to the job and dies).
#     (2) A tmux SERVER outlives any one job, so a pane that inherits the server's environment would see
#     whatever `ORCH_ENTRY` some EARLIER install exported. Forwarding the rendered value — including the
#     EMPTY one (see the presence rule below) — shadows that stale value instead of inheriting it.
# ⛔ The original comment claimed forwarding "keeps a re-resolution inside the cycle naming the entrypoint
# the job was installed with". No such re-resolution exists; do not restore that sentence.

# ⛔ `UV_CACHE_DIR` / `UV_LINK_MODE` ARE THE HALF #3108 LEFT OUT. That change rendered both keys into
# `launchd.plist.template` so every box pins uv's cache and link mode (#2159), but this list is the hop
# that decides whether a plist key reaches the tmux PANE — so the pin was delivered to the job and
# dropped here, and every controller pane kept uv's DEFAULT (a per-box cache and a copy-on-link store)
# while the plist read as if it were pinned. Case E below is the equality that names it; the direction
# of the repair is this list, never the template (a key removed from the template stops being pinned).

# ⛔ THE PIN KEYS ARE HERE BECAUSE THE JOB'S CYCLE READS THEM (agent-infra#2215 / #2231). `harness-refresh.sh`
# runs INSIDE this controller's cycle and decides from `HARNESS_PIN` / `HARNESS_PIN_FILE` / `HARNESS_REPO`
# whether this box is current and what to materialise if it is behind; `HARNESS_PIN_DIR` is the root the
# materialiser it launches puts the per-commit worktrees under (`cloud-cell-supervisor.sh`), so it is read
# one hop downstream but still inside this cycle. They are rendered into the plist by
# `launchd.plist.template` and would otherwise be dropped on the floor at this hop, which pins a Mac to
# `behind … pin NOT advanced` (exit 25) forever — the pane would inherit them only by accident from the
# tmux SERVER. Case E asserts this list and the plist's EnvironmentVariables dict agree in BOTH
# directions, so a key added to one side and not the other is a red, not a silent gap.

# ⛔ FORWARD ON PRESENCE, NEVER ON NON-EMPTINESS (review P1). An EMPTY value in the plist is a
# MEANING, not an absence: `install.sh` deliberately renders `OR` empty (#2040), which tells
# `orch-loop.sh` to DERIVE the repo slug from `$REPO`'s origin instead of using a literal. Skip an
# empty value and the pane inherits `OR` from the tmux SERVER — an operator's shell, or an earlier
# controller — and the box silently grades one repo's PR queue while dispatching into another, which
# is #2040's exact measured symptom. `${_v+x}` distinguishes "set to empty" (forward it) from
# "absent from this job" (leave it to the server), and only the first is ours to decide.
ENV_PREFIX=""
for _v in $CONTROLLER_ENV; do
  eval "_set=\${$_v+x}"
  if [ -n "${_set:-}" ]; then
    eval "_val=\${$_v-}"
    ENV_PREFIX="$ENV_PREFIX $_v=$(_shq "$_val")"
  fi
  unset _set _val
done

# ── the guard: create ONLY when there is no session, never attach ────────────────────────────────
if ! "$TMUX_BIN" has-session -t "=$S" 2>/dev/null; then
  # Fail CLOSED and by name: without this, a missing/unreadable loop is an exit-127 crash loop that
  # reads as "the controller keeps dying" instead of "the entry point cannot find its program".
  if [ ! -r "$O/orch-loop.sh" ]; then
    _lc_err "no readable controller at $O/orch-loop.sh — refusing to create a session that would die at once (check \$O; install.sh --start refuses the same way)"
    exit 78
  fi
  # /usr/bin/env is absolute: the pane's shell resolves it BEFORE the forwarded PATH is in effect.
  # The refusal witness is scoped to what THIS launch writes (see `_lc_refused`).
  _lc_mark_baseline
  "$TMUX_BIN" new-session -d -s "$S" \
    "exec /usr/bin/env$ENV_PREFIX /bin/bash $(_shq "$O/orch-loop.sh")" || exit $?
  # ⛔ A CREATE THAT "SUCCEEDED" IS NOT A CONTROLLER, AND THE TWO WAYS THIS LIES ARE OPPOSITE.
  # (a) A DEAD PANE'S SESSION LINGERS: tmux tears it down a beat later, not synchronously —
  #     `new-session -d -s S "exec /bin/bash -c 'exit 7'"` returns 0 and `has-session -t =S` is TRUE
  #     right after, FALSE ~300 ms later (measured 2026-10-18, tmux 3.8, isolated socket). So ONE
  #     immediate check proves nothing.
  # (b) A COLD SERVER IS NOT VISIBLE YET: against a tmux server that is still booting, `new-session -d`
  #     returns 0 and `has-session` can MISS for a moment — so "not listed yet" must not be read as
  #     "died", or a healthy cold start is a false failure (measured: an exit 69 at the first 200 ms
  #     check while the session appeared right after).
  # Hence: wait for APPEARANCE (bounded), then require it to STILL be there after a settle window (a).
  _w=0
  while [ "$_w" -lt 100 ]; do
    "$TMUX_BIN" has-session -t "=$S" 2>/dev/null && break
    sleep 0.1
    _w=$(( _w + 1 ))
  done
  if ! "$TMUX_BIN" has-session -t "=$S" 2>/dev/null; then
    _lc_refused && _lc_refusal_exit
    _lc_err "'$S' did not come up within 10s of new-session — see the pane output above"
    exit 69
  fi
  sleep 2
  if ! "$TMUX_BIN" has-session -t "=$S" 2>/dev/null; then
    # ⛔ A SINGLETON REFUSAL IS NOT A DEATH, AND launchd CANNOT SEE THE DIFFERENCE WITHOUT THIS (P1,
    # fresh-context review of #3846). The plist's program is `orch-pin-exec.sh`, which runs THIS wrapper,
    # so the job's `last exit code` is the WRAPPER's — and the wrapper used to answer 69 for anything
    # that died inside 2 s, which is exactly what a refusal looks like (`orch-loop.sh` now exits 75
    # before any cycle work). The loop's own 75 was therefore discarded, and the shipped
    # `harness-up` row for it could never fire: a correct refusal still read as `DIED … every attempt is
    # failing`, for ever, on a healthy box. The witness is the artifact the loop already writes — a
    # `[singleton]` line in its log — rather than `#{pane_dead_status}`, which is a tmux-version
    # dependency this launcher does not otherwise carry.
    _lc_refused && _lc_refusal_exit
    _lc_err "'$S' died within 2s of starting — see the pane output above"
    exit 69
  fi
fi

# ── the supervisor: block while the session lives ────────────────────────────────────────────────
# This is why KeepAlive is real supervision instead of decoration: while the controller runs, this
# process runs; when the controller ends, this process exits and launchd starts a fresh one. Placing
# the loop OUTSIDE the guard is what makes that true for a session this process did NOT create.
_STARTED="$(date +%s)"
while "$TMUX_BIN" has-session -t "=$S" 2>/dev/null; do sleep 5; done
_LIVED=$(( $(date +%s) - _STARTED ))

# ⛔ A REFUSAL THAT LANDS AFTER THE CREATE BRANCH'S TWO PROBES IS STILL A REFUSAL (P1-1, fresh-context
# review of #3846; MEASURED). Those probes cover ~2.1 s: the appearance check, then `sleep 2`. A refusal
# slower than that fell through to the supervisor above and ended here on an UNCONDITIONAL `exit 0` —
# so launchd recorded `last exit code 0`, `harness-up` printed its `EXITED-CLEAN` row (whose text
# asserts the opposite, "a 0 is never a refusal"), the REFUSED-SINGLETON/REFUSED-UNJUDGED rows could
# never fire, and under `KeepAlive` it repeated every `ThrottleInterval` on a healthy box. The trigger
# is a SLOW START, which is the incident box's own condition: `orch-loop.sh` takes the lock at
# `:2425`, after sourcing, `derive_or` (a `git` spawn) and the MAX_LOAD block, so 2 s is a warm-cache
# number, not a bound. Measured at the round-10 head with the shipped wrapper: a refusal at 0.5 s and
# 2.0 s -> rc 75; at 2.2 s / 2.5 s / 3.0 s -> rc 0.
# ⛔ AND IT IS SCOPED TO THIS ATTEMPT OR IT IS THE FALSE-PASS MIRROR. `_lc_refused` reads only the bytes
# this launch appended (`_LC_OFFSET`), and only when THIS process created the session: without that
# flag, a supervisor that attached to an existing session would read a historical `[singleton]` line as
# its own refusal and label a later, unrelated end a REFUSAL. That is the same defect as the stale-'O'
# arm in `case I stale`, moved one branch over.
# ⛔ NO LIFETIME BOUND IS NEEDED, AND ADDING ONE WOULD BE A GUESS: `[singleton]` has exactly ONE writer
# in this repo (`orch-loop.sh:2425`, the startup refusal), so a scoped witness that holds IS a refusal.
if [ "${_LC_WITNESS_SCOPED:-0}" = "1" ] && _lc_refused; then
  _lc_refusal_exit
fi

# ⛔ FLOOR THE RESTART RATE. `orch-loop.sh` REFUSES (exit 75, `[singleton]` in the log) at once when
# another controller holds `.orch.lock` — it used to print "already running" and exit 0 — and a
# session whose loop refuses to start dies in milliseconds either way, so the floor is unchanged and
# its reason is not. launchd already
# throttles KeepAlive to `ThrottleInterval` (10 s, rendered in the plist); this keeps the wrapper's
# own restart interval from ever being shorter than that, so a genuinely broken controller produces
# ONE line per window instead of a wall of them. It is a floor, not a fixed delay: a controller that
# ran for an hour exits immediately.
if [ "$_LIVED" -lt "$RESTART_FLOOR" ]; then sleep $(( RESTART_FLOOR - _LIVED )); fi

# ⛔ SAY HOW LONG IT RAN, AND SAY ONLY WHAT THIS PROCESS KNOWS. Exiting 0 after a controller that died
# in two seconds is indistinguishable in launchd.err from an idle box; the lifetime is the one datum that
# separates them. It stays exit 0 because a controller that ends normally is a legitimate state, so this
# is a diagnostic, not a verdict. ⛔ THE REFUSAL IS NO LONGER ONE OF THOSE STATES (agent-infra#2095):
# `orch-loop.sh` exits 75 when another controller holds the lock and this wrapper PROPAGATES it — the two
# early arms above, and the post-supervisor arm above them, because a refusal slower than ~2.1 s used to
# reach launchd as 0.
# ⛔ AND IT NO LONGER PRINTS A NUMBER IT DOES NOT HAVE (#3585). The literal was `(exit 0)` —
# THIS WRAPPER's status, printed beside the CONTROLLER's lifetime, where every reader took it as the
# controller's own and this tracker carried it for several beats as "the controller ends cleanly". That
# is the file's own false-green shape with the sign flipped: the one number that would have said "it
# ended normally" was fabricated, and a controller that DIED landed in launchd.err looking exactly like
# an idle box. The controller's status is not observable from here without `#{pane_dead_status}`, which
# this launcher deliberately does not depend on (a tmux-version dependency it otherwise carries
# nowhere), so the line names the fact it HAS and says the rest is unknown, instead of inventing a zero.
_lc_err "the '$S' controller session ended after ${_LIVED}s (this wrapper exits 0; the controller's own status is not observable here — see the pane output above)"
exit 0
