#!/usr/bin/env bash
# lane-loop.sh — the per-lane TURN LOOP, and the launch/exit record an operator can read (#4272).
#
# WHY THIS FILE EXISTS. `~/.ll2.sh` (the unversioned home-dotfile turn loop the cells run) writes
# `turn N started …` as its FIRST WRITE INSIDE THE LOOP, so a lane that leaves a 0-byte artifact
# proves only that the loop body never ran — "never launched", "launched and died before work" and
# "still queued" were indistinguishable, and an operator's only remaining instrument was the process
# table, which is wrong between turns by construction (`pi -p` runs once per turn, so `alive=0` in
# the gap reads as death — the reporter's own false deaths).
#
# THE INVARIANTS THIS FILE ADDS, and nothing else:
#   1. `LANE-LOOP-ENTER` is written BEFORE the premise check and before any turn: so
#        no `LANE-LAUNCH` and no `LANE-LOOP-ENTER`  → the lane never started
#        `LANE-LAUNCH` but no `LANE-LOOP-ENTER`     → launched, the loop never got to its first act
#        `LANE-LOOP-ENTER` but no `turn 1 started`  → the loop entered, no turn ever ran
#      (with `lane-launch.sh`, which writes `LANE-LAUNCH` before exec'ing this file, an ABSENT
#      artifact and a 0-byte artifact are the same verdict: never started. That is the point.)
#      ⛔ THAT RULE IS ABOUT ABSENCE, NOT ABOUT A HEADER-LESS NON-EMPTY FILE: a turn that truncates
#      `$A` leaves no header while it runs, so such a file is AMBIGUOUS (rewritten), never "never
#      started" — see docs/ops/lane-launch-record.md §2.2.
#   2. `lane-state between-turns …` is written before every turn after the first, so "between turns"
#      is a LINE IN THE ARTIFACT and needs no pid probe.
#   3. `LANE-EXIT rc=<n>` is written on EVERY exit path (EXIT trap), so a supervisor never needs the
#      process to know how the lane ended — including the signal codes (143/130/129).
#
# ⛔ WHAT THIS FILE DELIBERATELY DOES NOT DO: it does not change the turn budget, the retry shape, or
# the verdict vocabulary. `1` (turns exhausted) and `124` (every turn timed out) are honest and stay
# exactly as they are (#4272 §3.4). It adds no liveness CHECK — the fix is the record, not a quieter
# reporter (#4272 §5). And it never reads the process table to answer "did it start?".
#
# USAGE: lane-loop.sh <brief> <artifact> [max_turns=6] [turn_budget_s=2700]
#        PREMISE_CHECK=1 ISSUE=12407 REPO=o/r lane-loop.sh b.md a.md 6 2700
# EXIT:  0 = terminal marker seen · 1 = turns exhausted · 124 = every turn timed out
#        127 = the turn could not be executed at all · 2 = refused before work (usage/artifact/brief)
#        143/130/129 = the loop itself was signalled (and the artifact says so)
set -u
PROG="lane-loop"
B="${1:-}"; A="${2:-}"; M="${3:-6}"; TURN_BUDGET="${4:-2700}"
PI_BIN="${PI_BIN:-/usr/local/bin/pi}"
LANE_DONE_RE='^LANE-DONE: (DONE|PARTIAL|BLOCKED)'

die_usage() {
  printf '%s: %s\n' "$PROG" "$*" >&2
  printf 'usage: lane-loop.sh <brief> <artifact> [max_turns=6] [turn_budget_s=2700]\n' >&2
  exit 2
}
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# --- THE TURN BOUND IS THE SHIPPED PRIMITIVE, not a second hand-written probe (#2046). -----------
# ll2.sh probed `command -v timeout` and fell back to a python3 shim. That works, but a second
# implementation of "bound a command portably" is exactly the drift `scripts/lib/bounded.sh` exists
# to prevent (it resolves `timeout` -> `gtimeout` -> an internal watchdog in ONE place, and the
# portability gate flags a bare `timeout ...` call as `timeout-absent-on-macos`). It is farmed onto
# every cell (`lib_srcs`), so a box without it is a broken deployment and is REFUSED by name rather
# than silently run unbounded.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
BOUNDED_LIB=""; BOUND_KIND="unavailable"
for _c in "${HERE:-}/../lib/bounded.sh" "${AGENT_INFRA_PATH:-}/scripts/lib/bounded.sh" "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
  [ -n "$_c" ] && [ -f "$_c" ] || continue
  BOUNDED_LIB="$_c"; break
done
if [ -n "$BOUNDED_LIB" ]; then
  # shellcheck source=/dev/null
  . "$BOUNDED_LIB"
  if ! tb_resolve_timeout; then BOUNDED_LIB=""; BOUND_KIND="invalid"
  else BOUND_KIND="$TB_TIMEOUT_KIND"; fi
fi

# --- THE ARTIFACT MUST BE WRITABLE BEFORE ANY WORK (#4272 §3.1, fail-closed) ---------------------
# A lane that cannot write its artifact cannot be supervised, and every turn it runs would be work
# whose outcome is unrecordable — measured: `>>"$A"` failed on every write with the loop still
# running all its turns, then exited 1, leaving NO artifact (indistinguishable from "never
# launched"). Refusing here keeps the load-bearing invariant true: an absent artifact means the
# lane never started. The bare `$1: unbound variable` crash this replaces was the same class one
# argv over: rc=1 from `set -u`, no artifact, nothing named.
[ -n "$A" ] || die_usage "an artifact path is required — without it the lane leaves nothing a supervisor can read"
case "$A" in /*) ;; *) die_usage "the artifact must be an ABSOLUTE path (the lane's cwd is the checkout it runs in, not the launch dir)" ;; esac
# ⛔ THE TURN COUNT AND THE BUDGET ARE VALIDATED, because both have a LYING default: `seq 1 abc`
# runs NO turn and the loop then printed `LANE-DONE: PARTIAL / turns exhausted (abc)`, and a budget of
# `0` means *unbounded* to `tb_timeout` — a lane with no silence bound at all. Neither is a lane
# outcome, so both refuse (2) before any write.
case "$M" in ''|*[!0-9]*) die_usage "max_turns must be a positive integer, got '$M'" ;; esac
case "$TURN_BUDGET" in ''|*[!0-9]*) die_usage "turn_budget_s must be whole seconds, got '$TURN_BUDGET'" ;; esac
mkdir -p "$(dirname "$A")" 2>/dev/null || true
if ! printf '' >>"$A" 2>/dev/null; then
  printf '%s: cannot write the artifact %s — refusing to run a lane whose work would be unrecordable\n' "$PROG" "$A" >&2
  exit 2
fi

LANE_EXIT_WRITTEN=0
# --- THE RECORD SURVIVES THE TURN (#4272) --------------------------------------------------------
# ⛔ THE TURN IS TOLD TO "keep $A updated", and a model that answers that with a WRITE-STYLE rewrite
# of its report erases `LANE-LAUNCH` and `LANE-LOOP-ENTER` from the artifact — after which the state
# table reads **never started** for a lane that ran every one of its turns. MEASURED against this
# file: one truncating turn left an artifact whose only record lines were `turn 1 ended rc=0`,
# `LANE-DONE: PARTIAL` and `LANE-EXIT rc=1`, i.e. `LANE-LAUNCH=0 LANE-LOOP-ENTER=0` — the exact
# false verdict the whole change exists to remove, produced by the harness's own prompt. So the two
# header lines are held in memory and RE-ASSERTED verbatim (with one `lane-record:` note saying why)
# whenever a turn has removed them. The artifact's append-only grammar (doc §2.1) therefore holds
# even when a turn does not cooperate, which is the only way "absence ⇒ never started" stays true.
LAUNCH_LINE=""; ENTER_LINE=""; TURN_LINE=""
# ⛔ EVERY WRITE IS PRECEDED BY A LINE BOUNDARY (review cycle 2, P1). An artifact whose last line has
# no trailing newline (a model report, a `printf` without \n) GLUES the next appended line onto it:
# `LANE-LOOP-ENTER` then matches no `^`-anchored reader for the whole of turn 1 (row 2 of the state
# table reads "launched, never got to its first act" — false), and a glued `LANE-DONE` becomes
# `LANE-DONE: DONELANE-LAUNCH …`, which a `grep -m1 '^LANE-DONE: '` consumer reads as a verdict. One
# byte restores the boundary; the repo already does exactly this (scripts/review-pr.sh).
ensure_newline() {
  [ -s "$A" ] || return 0
  [ -n "$(tail -c1 "$A" 2>/dev/null)" ] || return 0
  printf '\n' >>"$A" 2>/dev/null || true
}
ensure_record() {      # <what removed it> — idempotent; no-op before the header has been written
  local tag="$1" need=0 lost=""
  [ -n "${ENTER_LINE:-}" ] || return 0
  if [ -n "${LAUNCH_LINE:-}" ] && ! grep -qxF "$LAUNCH_LINE" "$A" 2>/dev/null; then
    need=1; lost="launch"
  fi
  grep -qxF "$ENTER_LINE" "$A" 2>/dev/null || { need=1; lost="${lost:+$lost,}enter"; }
  # The CURRENT turn's own heartbeat is re-asserted too, so the recovered artifact still says a turn
  # ran (an earlier turn's `turn N started`/`ended` pair is genuinely lost — doc §4 states that limit).
  if [ -n "${TURN_LINE:-}" ] && ! grep -qxF "$TURN_LINE" "$A" 2>/dev/null; then
    need=1; lost="${lost:+$lost,}turn"
  fi
  [ "$need" = 1 ] || return 0
  # ⛔ THE NOTE NAMES WHAT WAS ACTUALLY LOST (review, P2): the first revision printed "lost its
  # launch/enter lines" even when only a turn heartbeat had been edited out, so the forensic marker
  # other readers use to distrust the history above it was false in both clauses.
  printf 'lane-record: the artifact lost its %s line(s) (%s rewrote it — "keep the artifact updated" invites a truncating write); re-asserting them verbatim, newest last\n' "$lost" "$tag" >>"$A" 2>/dev/null || true
  if [ -n "${LAUNCH_LINE:-}" ] && ! grep -qxF "$LAUNCH_LINE" "$A" 2>/dev/null; then
    printf '%s\n' "$LAUNCH_LINE" >>"$A" 2>/dev/null || true
  fi
  grep -qxF "$ENTER_LINE" "$A" 2>/dev/null || printf '%s\n' "$ENTER_LINE" >>"$A" 2>/dev/null || true
  if [ -n "${TURN_LINE:-}" ] && ! grep -qxF "$TURN_LINE" "$A" 2>/dev/null; then
    printf '%s\n' "$TURN_LINE" >>"$A" 2>/dev/null || true
  fi
}
lane_exit_record() {   # <rc> — ALWAYS last, so the observed rc is the one the process really returned
  local rc="$1"
  [ "$LANE_EXIT_WRITTEN" = "1" ] && return 0
  LANE_EXIT_WRITTEN=1
  ensure_record "the exit path"
  command -v tb_watchdogs_reap >/dev/null 2>&1 && tb_watchdogs_reap >/dev/null 2>&1
  command -v tb_bound_cleanup  >/dev/null 2>&1 && tb_bound_cleanup  >/dev/null 2>&1
  ensure_newline
  printf 'LANE-EXIT rc=%s ts=%s\n' "$rc" "$(now)" >>"$A" 2>/dev/null || true
}
on_signal() {          # the loop itself was signalled: name it, then let the EXIT trap record the code
  printf 'LANE-SIGNAL name=%s ts=%s\n' "$1" "$(now)" >>"$A" 2>/dev/null || true
  case "$1" in INT) exit 130 ;; HUP) exit 129 ;; *) exit 143 ;; esac
}
trap 'lane_exit_record $?' EXIT
trap 'on_signal SIGTERM' TERM
trap 'on_signal SIGINT' INT
trap 'on_signal SIGHUP' HUP

# --- THE HEARTBEAT BEFORE WORK: the line that makes "started, never turned" sayable ---------------
brief_state="missing"; brief_sha=""
if [ -n "$B" ] && [ -r "$B" ]; then
  brief_state="readable"
  brief_sha="$(sha256sum "$B" 2>/dev/null | cut -d' ' -f1)"
  [ -n "$brief_sha" ] || brief_sha="$(shasum -a 256 "$B" 2>/dev/null | cut -d' ' -f1)"
fi
# ⛔ THE RESOLVED BINARY IS NAMED IN THE RECORD, for the same reason `lane-exec.sh` names the model:
# an ambient `PI_BIN` must not be able to change which binary ran without leaving a line that says so.
# The line is BUILT FIRST and held in ENTER_LINE, because `ensure_record` has to be able to re-assert
# it verbatim after a turn rewrites the artifact.
ENTER_LINE="$(printf 'LANE-LOOP-ENTER ts=%s host=%s pid=%s ppid=%s brief=%s brief_state=%s brief_sha256=%s pi=%s bound=%s turns=%s turn_budget=%ss' \
  "$(now)" "$(uname -n 2>/dev/null || echo unknown)" "$$" "$PPID" "${B:-}" "$brief_state" "${brief_sha:-<none>}" "$PI_BIN" "$BOUND_KIND" "$M" "$TURN_BUDGET")"
# The launcher's record (if this loop was launched by one) is snapshotted too: it is the line that
# separates "never started" from "launched, never turned", so a turn must not be able to delete it.
LAUNCH_LINE="$(grep '^LANE-LAUNCH v1 ' "$A" 2>/dev/null | tail -1)"
# ⛔ THE TERMINAL CHECK IS SCOPED TO THIS LAUNCH. The launcher APPENDS, so an artifact reused for a
# relaunch still carries the PREVIOUS run's `LANE-DONE`/`LANE-EXIT`: a whole-file grep then exits 0
# having run ZERO turns, and the appended `LANE-EXIT rc=0` sits under the older `rc=1` (grammar:
# newest last) so every reader concludes the relaunch succeeded. Measured before this fix: run1
# `--turns 1` rc=1, run2 on the SAME artifact rc=0 with `turns started in total: 1`.
# The offset is taken HERE — at the launch boundary, BEFORE this run's own first record line.
START_OFF="$(wc -c <"$A" 2>/dev/null | tr -d ' ')"; START_OFF="${START_OFF:-0}"
this_launch_has_verdict() {   # only bytes written since this launch can decide THIS launch
  local sz
  sz="$(wc -c <"$A" 2>/dev/null | tr -d ' ')"; sz="${sz:-0}"
  # ⛔ A TRUNCATING REWRITE MOVED THE VERDICT BELOW THE OFFSET (review cycle 2, P1): a turn that
  # rewrites `$A` shorter than START_OFF puts its own `LANE-DONE` where `tail -c +N` cannot see it
  # (`tail` prints nothing when N > size), so a lane that DID reach a verdict was reported
  # `turns exhausted … without a terminal marker` with rc=1 — two contradictory verdicts, newest
  # false. If the file is now SMALLER than the launch offset, that rewrite destroyed the older
  # verdict(s) with the rest of the file, so any verdict present is this launch's.
  if [ "$sz" -ge "$START_OFF" ]; then
    tail -c "+$((START_OFF + 1))" "$A" 2>/dev/null | grep -qE "$LANE_DONE_RE" && return 0
  else
    grep -qE "$LANE_DONE_RE" "$A" 2>/dev/null && return 0
  fi
  # ⛔ THE VERDICT COUNTS ONLY WHEN AN ANCHORED LINE CARRIES IT (review cycle 5, P2 #2). Asking the
  # bare mid-line reader here was a fail-OPEN: with the artifact unwritable, the repair could not land,
  # yet every later call still "saw" the mid-line marker — measured, `--turns 2` and `--turns 3` exited
  # 0 with ZERO anchored verdicts (`--turns 1` happened to fail closed). So the arm IS the repair, and
  # the repair verifies its own write: the loop exits 0 only when the record really carries the verdict.
  repair_midline_verdict && return 0
  return 1
}
# ⛔ AND A VERDICT WITH NO LINE BREAK BEFORE IT (review cycle 3), read as NARROWLY as it can be read
# (review cycle 4, P1: cycle 3's first attempt was a FAIL-OPEN and is REPLACED, not patched).
#
# The problem cycle 3 addressed is real: a turn that writes its marker without leading with `\n` leaves
# it MID-LINE (`…my reportLANE-DONE: DONE`), where a `^`-anchored match cannot see it, so the loop spent
# every remaining turn and appended `LANE-DONE: PARTIAL / turns exhausted (N)` UNDER the lane's own DONE.
#
# But "the last line CONTAINS the token" is not the same claim, and it MANUFACTURED verdicts out of
# prose: measured, `I cannot claim LANE-DONE: DONE because the tests fail` → rc 0 with an anchored
# `LANE-DONE: DONE`, i.e. a lane saying it did NOT finish recorded as finished. A false DONE is
# fail-OPEN, strictly worse than the false `turns exhausted` (fail-CLOSED) it replaced. So:
#   · the marker must TERMINATE the last line (a SUFFIX match). Prose wrapped around it cannot match,
#     and when two markers sit on one line the suffix is the newest — the grammar's own "newest last";
#   · it must belong to THIS launch: the line must START at or after the launch offset, exactly as the
#     anchored arm requires. Without that, a turn that rewrites `$A` shorter and leaves a pre-launch
#     line ending `prior reportLANE-DONE: DONE` had it adopted as this launch's verdict (measured,
#     cycle 4 P2 — the cycle-2 class re-opened along the mid-line path);
#   · and the repair must have LANDED. If the write fails the marker is NOT counted: exiting 0 with no
#     anchored verdict would be a claim the artifact does not carry.
last_line_marker() {   # prints DONE|PARTIAL|BLOCKED for a marker GLUED to the end of this launch's last line
  local last sz last_len v
  [ -s "$A" ] || return 1
  last="$(tail -n 1 "$A" 2>/dev/null)"
  case "$last" in
    *"LANE-DONE: DONE")    v="DONE" ;;
    *"LANE-DONE: PARTIAL") v="PARTIAL" ;;
    *"LANE-DONE: BLOCKED") v="BLOCKED" ;;
    *) return 1 ;;
  esac
  # ⛔ AND THE MARKER MUST BE **GLUED TO A WORD**, which is the only signature of a MISSING NEWLINE
  # (review cycle 5, P2 #1). A suffix match alone could not tell what the turn ASSERTED from what it
  # QUOTED at the end of a sentence: measured, `the last line should read: LANE-DONE: DONE` → rc 0 with
  # a manufactured anchored DONE, and this fleet writes ABOUT these markers constantly, so that is not a
  # contrived shape. A turn that forgets the `\n` glues the marker onto its last word (`…my
  # reportLANE-DONE: DONE`); a sentence that mentions it has WHITESPACE before it. Accepted residual: a
  # turn that describes the marker at the very end of its last line with no space before it is still
  # indistinguishable — the `lane-record:` note directly above the verdict is the attribution.
  pre="${last%"LANE-DONE: $v"}"
  [ -n "$pre" ] || return 1     # column 0 = anchored, and the anchored arms already own that case
  # ⛔ THE CHARACTER BEFORE THE MARKER MUST BE A WORD CHARACTER — not merely "not a space" (review
  # cycle 6, P3): a QUOTATION ends in `"` or a backtick, so `the expected output is "LANE-DONE: DONE` and
  # ``a reader consumes `LANE-DONE: DONE`` slipped through a whitespace-only test with rc 0 and a
  # manufactured verdict — the same fail-OPEN class, one character away. Glue-to-a-word is the only
  # shape a forgotten line break produces (`…my reportLANE-DONE: DONE`); anything else is prose, and
  # prose fails CLOSED here.
  case "$pre" in
    *[!A-Za-z0-9]) return 1 ;;
  esac
  sz="$(wc -c <"$A" 2>/dev/null | tr -d ' ')"; sz="${sz:-0}"
  # ⛔ AND A TRUNCATING REWRITE MAKES A MID-LINE MARKER UNATTRIBUTABLE, so this arm declines (fail
  # CLOSED) instead of guessing: below the boundary the surviving bytes may be pre-launch, and a glued
  # marker there is exactly the reviewer's P2 — `prior reportLANE-DONE: DONE` from BEFORE the launch,
  # adopted as this launch's verdict, rc 0. The ANCHORED arm keeps its own (cycle-2) truncation rule;
  # this one only ever ADDS a verdict to the record, so it must never be the looser of the two.
  [ "$sz" -ge "$START_OFF" ] || return 1
  last_len="$(printf '%s' "$last" | wc -c | tr -d ' ')"; last_len="${last_len:-0}"
  [ "$((sz - last_len))" -ge "$START_OFF" ] || return 1
  printf '%s' "$v"
  return 0
}
# ⛔ AND IT IS MADE READABLE, not merely noticed. Detecting the mid-line verdict fixes the loop's OWN
# decision, but the artifact would still carry a verdict no `^`-anchored reader (a supervisor,
# `grep -m1 '^LANE-DONE: '`) can find. So the verdict is re-asserted verbatim on its own line under a
# note that says why — append-only, nothing invented. The return status is the FAIL-CLOSED arm: it is
# 0 only when the anchored line is really there afterwards.
repair_midline_verdict() {   # 0 ONLY when the artifact now carries this launch's anchored verdict
  local v
  v="$(last_line_marker)" || return 1
  [ -n "$v" ] || return 1
  ensure_newline
  printf 'lane-record: the turn wrote its verdict without a line break before it (mid-line, which no ^-anchored reader can see); re-asserting "LANE-DONE: %s" verbatim\n' "$v" >>"$A" 2>/dev/null || true
  printf 'LANE-DONE: %s\n' "$v" >>"$A" 2>/dev/null || true
  # ⛔ AND THE LANDED CHECK IS LAUNCH-SCOPED (review cycle 6, P3): `grep -qxF` over the WHOLE file
  # accepted a verdict that only a PREVIOUS run had written — on a relaunch whose artifact went
  # read-only, the loop exited 0 having written no note and no verdict of its own. The same
  # `tail -c +START_OFF` bound every other read uses applies here.
  tail -c "+$((START_OFF + 1))" "$A" 2>/dev/null | grep -qxF "LANE-DONE: $v"
}
ensure_newline
printf '%s\n' "$ENTER_LINE" >>"$A"

# ⛔ THE RANGE IS A NAMED, RECORDED REFUSAL, not a silent pre-write exit (review pass 1, P1/P2). The
# SYNTAX checks above stay before the artifact write — a non-numeric argv must leave no artifact, so
# `never started` stays true. But a numeric-but-unrunnable argv (`--turns 0`, a 0 budget, which
# `tb_timeout` reads as UNBOUNDED) is a REFUSAL the artifact can carry, and carrying it is what keeps
# the state table honest: `LANE-LAUNCH` with no `LANE-LOOP-ENTER` must mean a kill, never a bad argv.
if [ "$M" -lt 1 ] || [ "$TURN_BUDGET" -lt 1 ]; then
  printf 'LANE-DONE: BLOCKED\nrefused: max_turns=%s turn_budget=%ss is not runnable (both must be >= 1; a 0 budget means unbounded) — nothing was attempted\n' "$M" "$TURN_BUDGET" >>"$A"
  echo "$PROG: REFUSED — max_turns=$M turn_budget=$TURN_BUDGET (both must be >= 1)" >&2
  exit 2
fi

# ⛔ AND THE PER-TURN LOG IS CHECKED TOO (review pass 1, P3). `$A` writability does not cover `$A.log`:
# measured, `$A.log` as a directory made every turn's redirection fail with rc=1, which fell through to
# `turn N ended rc=1` and then `LANE-DONE: PARTIAL / turns exhausted` — a lane that never executed a
# single turn reporting that its turns were used up. That is a false verdict, so it refuses instead.
if ! : >>"$A.log" 2>/dev/null; then
  printf 'LANE-DONE: BLOCKED\nrefused: cannot write the per-turn log %s.log — nothing was attempted\n' "$A" >>"$A"
  echo "$PROG: REFUSED — cannot write the per-turn log $A.log" >&2
  exit 2
fi

# No portable bound resolved: REFUSE, naming it. Running the turns unbounded would be a lane whose
# silence nothing bounds — the #2046 fail-open shape — and the record already says `bound=unavailable`.
if [ -z "$BOUNDED_LIB" ]; then
  printf 'LANE-DONE: BLOCKED\nrefused: no portable turn bound (scripts/lib/bounded.sh not found or TB_TIMEOUT_KIND=%s) — nothing was attempted\n' "$BOUND_KIND" >>"$A"
  echo "$PROG: REFUSED — no portable turn bound; looked for ../lib/bounded.sh, \$AGENT_INFRA_PATH/scripts/lib, \$HOME/.pi/agent/scripts/lib" >&2
  exit 2
fi

# A brief that is not readable on the box is the (c) failure mode of #4272, and it is NOT a lane
# failure — it is a dispatch that cannot start. Named here, before the first turn, so the artifact
# says so instead of the lane burning a bounded turn on a FileNotFoundError nobody sees.
if [ "$brief_state" != "readable" ]; then
  printf 'LANE-DONE: BLOCKED\nrefused: the brief %s is not readable on this box (nothing was attempted)\n' "${B:-<empty>}" >>"$A"
  echo "$PROG: REFUSED — brief not readable: ${B:-<empty>}" >&2
  exit 2
fi

# --- DEFECT 2 of ll.sh, kept: premise check ------------------------------------------------------
if [ "${PREMISE_CHECK:-0}" = "1" ] && [ -n "${ISSUE:-}" ]; then
  st=$(GH_LIMIT_ESSENTIAL=1 tb_timeout 120 gh issue view "$ISSUE" --repo "${REPO:-daniel-ospina/tortoise}" \
        --json state --jq .state 2>/dev/null)
  case "$st" in
    OPEN) : ;;
    "")
      # A no-read is NOT an absence: say the premise was unverified and STILL RUN, so the outcome
      # is attributable to the lane, not to a gh hiccup. Never silently treat unreadable as open.
      printf 'premise: issue #%s state UNREADABLE — proceeding UNVERIFIED\n' "$ISSUE" >>"$A"
      echo "$PROG: premise UNREADABLE for #$ISSUE — proceeding unverified" >&2 ;;
    *)
      # A refused dispatch is an ANSWER, not a failure: say so where a human will look.
      printf 'LANE-DONE: BLOCKED\nrefused: issue #%s state=%s (want OPEN)\n' "$ISSUE" "$st" >>"$A"
      echo "REFUSED: issue #$ISSUE state=$st" >&2
      exit 0 ;;
  esac
fi

timeouts=0
for i in $(seq 1 "$M"); do
  if [ -f "$A" ] && this_launch_has_verdict; then echo term >>"$A.loop"; exit 0; fi

  # --- between turns is a LINE, not a pid probe (#4272 §3.3) ------------------------------------
  if [ "$i" -gt 1 ]; then
    printf 'lane-state between-turns ts=%s last_turn=%s last_rc=%s next_turn=%s\n' \
      "$(now)" "$((i-1))" "${last_rc:-unknown}" "$i" >>"$A"
  fi

  # --- DEFECT 3 of ll.sh, kept: heartbeat BEFORE the turn, so a hung turn leaves a timestamp ------
  TURN_LINE="$(printf 'turn %s started %s budget=%ss' "$i" "$(now)" "$TURN_BUDGET")"
  printf '%s\n' "$TURN_LINE" >>"$A"
  echo "turn$i" >>"$A.loop"

  if [ "$i" = 1 ]; then
    prompt="Read $B in full and execute it. Keep $A updated after every step, not at the end. End with 'LANE-DONE: PENDING' unless finished."
  else
    prompt="Continue the lane: read $B, then $A, do the next unfinished step. Keep $A updated after every step. End with 'LANE-DONE: PENDING' unless finished."
  fi

  # --- DEFECT 1 of ll.sh, kept: the turn is BOUNDED. 124 is timeout(1)'s own code. ---------------
  tb_timeout "$TURN_BUDGET" "$PI_BIN" -p "$prompt" >>"$A.log" 2>&1
  rc=$?
  last_rc="$rc"
  # ⛔ SNAPSHOT THE VERDICT BEFORE WE APPEND ANYTHING. A truncating turn leaves a verdict BELOW the
  # launch offset, and our own recovery/appends grow the file back over that offset — so evaluating
  # the scope AFTER writing "turn N ended" + the recovered header misses the turn's own verdict
  # (measured: rc=1 with the turn's `LANE-DONE: DONE` in the file and `PARTIAL` appended under it).
  TURN_HAS_VERDICT=0
  this_launch_has_verdict && TURN_HAS_VERDICT=1
  ensure_newline
  if [ "$rc" = 127 ] || [ "$rc" = 126 ]; then
    # 126 = found but NOT EXECUTABLE (a directory at $PI_BIN, a lost +x after a bad pin/extract).
    # Left unmapped it burned every bounded turn and reported "turns exhausted" — a false verdict
    # about work that never ran (review, P2). Both are "the turn could not be executed at all".
    printf 'LANE-DONE: BLOCKED\nrc=%s: the turn could not be executed at all (not a lane failure)\n' "$rc" >>"$A"
    echo "$PROG: rc=$rc executing $PI_BIN — check it exists and is executable" >&2
    exit "$rc"
  fi
  if [ "$rc" = 124 ]; then
    timeouts=$((timeouts+1))
    printf 'turn %s TIMED OUT after %ss (rc=124)\n' "$i" "$TURN_BUDGET" >>"$A"
  else
    printf 'turn %s ended rc=%s %s\n' "$i" "$rc" "$(now)" >>"$A"
  fi
  # ⛔ AFTER the turn, not before: this is the point at which a truncating rewrite is observable.
  ensure_record "turn $i"
  # ⛔ AND A VERDICT REACHED ON THE LAST TURN IS NOT "TURNS EXHAUSTED" (review, P1). The check at the
  # top of the loop runs only BEFORE a turn, so `--turns 1` with a turning stub that ends `LANE-DONE:
  # DONE` wrote `LANE-DONE: PARTIAL / turns exhausted (1) without a terminal marker` two lines under
  # its own `DONE` and exited 1 — a false statement in the record, and the inverse of the documented
  # "0 = a terminal marker was seen". The artifact said both, and the newest line won.
  if [ "$TURN_HAS_VERDICT" = "1" ]; then echo term >>"$A.loop"; exit 0; fi
done

if [ "$timeouts" = "$M" ]; then
  printf 'LANE-DONE: BLOCKED\nevery turn timed out at %ss — the shape of the work does not fit the budget; narrow it\n' "$TURN_BUDGET" >>"$A"
  exit 124
fi
printf 'LANE-DONE: PARTIAL\nturns exhausted (%s) without a terminal marker\n' "$M" >>"$A"
exit 1
