#!/usr/bin/env bash
# cell-lane-preflight.test.sh — the capability gate must NAME which of the two defects it saw
# (agent-infra#2935).
#
# Everything here runs against a STUB `pi` on PATH. That is deliberate: the gate's whole value is
# that it distinguishes "the request never resolved" from "the request resolved and the process never
# returned", and those two are only distinguishable when you control when the answer appears and
# when the process ends. A test against the real provider can observe one of them and, on a healthy
# day, only the boring one.
#
# ── WHAT EACH ARM PINS, AND THE FAILURE IT PREVENTS ─────────────────────────────────────────────
# A1  answer + return                      → `ok`, exit 0.  The gate must PASS a good box, or it is
#                                            an outage dressed as a guard.
# A2  answer, then never return            → `refused why=exit-hang`, exit 3. THIS IS #2935: the
#                                            answer arrives and the process does not exit. A gate
#                                            that reports this as `ok` (because output appeared) or
#                                            as `no-answer` (because it grepped for output bytes)
#                                            sends the operator to the wrong owner.
# A3  nothing ever answers                 → `refused why=no-answer`, exit 3, and `attempts=2` — the
#                                            retry is pinned because a transient blip must not
#                                            refuse a dispatch wave on the first failure.
# A4  answered, exits non-zero             → `refused why=call-failed`, exit 3 (not `ok`: a call that
#                                            failed still "answered").
# A5  no key anywhere                      → exit 2 (CANNOT MEASURE). A keyless lane run is exactly
#                                            the run that reports `(no response)` 55 minutes later;
#                                            the gate must refuse rather than measure nothing.
# A6  `pi` absent                          → exit 2, `why=pi-missing`.
# A7  the keys file sets HOME              → this process's HOME is UNCHANGED. `keys.env` is arbitrary
#                                            code and `cloud-cell-bringup.sh` documents that it may
#                                            set HOME; sourcing it here would move `$HOME/.pi/agent`
#                                            out from under the very agent being measured.
# A8  the banner is not an answer          → a stub that writes 4 KB of extension banners and never
#                                            the token is A3's case, not `ok`. This is the artifact
#                                            the first cut of the measurement hit: `first byte` is a
#                                            banner at ~1 s on every box, including the broken ones.
# A10 hangs BEFORE it ever answers       → `refused why=no-return`, exit 3, `alive_at=`, `attempts=2`.
#                                            THIS IS THE ARM THE GATE WAS VACUOUS FOR: a box whose
#                                            provider is blackholed, whose proxy drops, or whose
#                                            extension set hangs before the first token never produces
#                                            the token, so before `no-return` existed it could only emit
#                                            `no-answer` — the WARN arm — and was dispatched anyway,
#                                            for ever. (Reproduced: `why=no-answer alive_at=3s
#                                            attempts=1`, run_agent proceeded and launched.)
# A11 a hang that does NOT repeat        → `why=no-answer` (the WARN side), attempts=2. The SAME first
#                                            sample as A10, with a fast failure second: this is what
#                                            makes A10 a property of the box rather than a verdict on
#                                            one slow sample, and it is why a healthy-but-slow box
#                                            (answer 29 s, exit 30.4 s at a 30 s bound) is not refused.
# A12 the probe kills the GROUP          → a stub whose `pi` spawns a child leaves NO child behind
#                                            (#2163's class, measured here on this file's own first cut:
#                                            `pgrep -fl "sleep 300"` found the surviving child). The
#                                            probe is re-invoked every controller cycle on the sick box,
#                                            so the leak compounds where it can least be afforded.
# A13 the credential follows --provider  → a `--provider venice` lane on a box holding only
#                                            `VENICE_API_KEY` is measurable, not `keys-unreadable`.
# A14 an empty `--model`                 → `refused why=misconfigured`, exit 2: a deterministic
#                                            misconfiguration, never an absent answer (measured before
#                                            this arm: `pi -p --provider  --model  …`, reported as a
#                                            network arm the caller warns on).
# A16 fresh checkout                       → `ok`, exit 0, carrying `behind=0`. #3932's gate must PASS
#                                            a current box, or it is the outage it was built to prevent.
# A17 stale checkout                       → `refused why=stale-code`, exit 3, carrying the distance
#                                            (`behind=3 max_behind=2`); and the SAME repo at a higher
#                                            threshold is `ok` + `behind=3`, so the arm pins the
#                                            THRESHOLD rather than "any repo refuses".
# A18 a fetch that FAILS                   → `behind=unknown`, exit 0 — never the count left behind by
#                                            the last successful fetch. This is the false PASS the
#                                            reading exists to remove: a box 500 commits behind, last
#                                            fetched a month ago, answering `behind=8` and READY.
# A19 no checkout to measure               → `repo=none behind=unknown`, exit 0: the CI/dev path (every
#                                            other arm here runs it), reported and never refused.
# A20 a bad threshold                      → exit 2 (`why=usage`), not a silent `ok`.
# A21 a checkout at $PWD                   → measured with NOTHING named: the production default (this
#                                            change's review, P1-1). The pre-fix candidate list was
#                                            `$HOME/tortoise` / `$HOME/agent-infra` only, so on every
#                                            box the reading was measured on the gate answered
#                                            `repo=none behind=unknown → ok` — inert where it had to
#                                            fire — and no arm noticed, because every arm passed
#                                            `CELL_PREFLIGHT_REPO` explicitly.
# A22 the CELL layout                      → `HOME` has no checkout and the harness is at
#                                            `${CELL_HOME}/agent-infra`; still measured.
# A23 `HOME` unset                         → the verdict line STILL CARRIES `repo=`/`behind=`. Pre-fix,
#                                            `$HOME/tortoise` under `set -u` aborted inside `$( )` and
#                                            the readiness field VANISHED instead of saying `unknown`.
# A24 a NAMED checkout                     → `--repo` reaches the same reading; and a named path that
#                                            is not a checkout is REPORTED, never replaced by a guess
#                                            (looking somewhere other than where you were told is the
#                                            same defect one step later).
# A25 a checkout with NO fetch refspec     → the count is still MEASURED. `git fetch origin main`
#                                            refreshes `origin/main` only by git's OPPORTUNISTIC UPDATE,
#                                            which needs a configured `remote.origin.fetch`; without it
#                                            the fetch exits 0 and leaves the stale ref, so the gate
#                                            printed `behind=0` on a 3-behind checkout. Measured.
# A26 the SUITE is hermetic against the     → the probe runs OUTSIDE the checkout the suite was
#     checkout it was STARTED IN               STARTED IN. THE ARM THAT WAS RED IN CI: `resolve_repo`
#                                            tries `$PWD` FIRST, so any arm invoking the probe without
#                                            controlling its cwd measured the caller's checkout —
#                                            `bash-suites (7)` failed with `A13 … why=stale-code …
#                                            repo=agent-infra behind=2024`, and the suite `git fetch`-ed
#                                            (and here `pull`-ed) a live worktree as a side effect.
# A27 `behind == MAX_BEHIND` is READY      → the documented semantics are "refuse when MORE than", so
#                                            the boundary itself must not refuse. `-gt` → `-ge` left the
#                                            whole suite green, so nothing pinned it (review of
#                                            92ec5cd67, P2-1).
# A28 a PR-BRANCH worktree over the          → `ok` + `role=branch` + `stale_base=1`, exit 0. The count
#     threshold                              is the same number A17 REFUSES on, and the difference is
#                                            what the tree IS: on a base it is the distance from main, on
#                                            a branch it is mostly main's own unmerged commits — i.e. the
#                                            fixer's ASSIGNED WORK. Refusing it there is a deadlock the
#                                            refused process can never clear (review of 38f24c074, P1).
# A29 a NAMED SUBDIRECTORY of a checkout    → measured, as `repo=<the checkout>`. `spawn-gate.sh`
#                                            names `$PWD`/`$WIP_PATH` unconditionally, so pre-fix every
#                                            spawn whose cwd was not the tree's root degraded to
#                                            `reason=not-a-checkout` → `behind=unknown` → admitted on a
#                                            WARN (review of 38f24c074, P3-1).
# A30 a named path that is in NO checkout   → still `reason=not-a-checkout`: the walk-up in A29 must not
#                                            invent a checkout for a directory that has none.
# A31 a fetch that LOSES the ref lock race  → still MEASURED (`behind=3`), via ONE bounded retry. Every
#                                            lane fetches into the same clone per spawn, so concurrent
#                                            probes CAS-race on `refs/remotes/origin/main` — MEASURED at
#                                            7 of 8 concurrent fetches failing in one wave. Publishing
#                                            that as `behind=unknown` silences the gate exactly during a
#                                            dispatch wave (review of 38f24c074, P3-3).
# A32 a fetch that fails for a NETWORK      → NOT retried (`fetch_attempts=1`): the retry above is scoped
#     reason, not a lock                     to the concurrency class, so a dead network does not buy
#                                            itself two more bounds of wall clock on the spawn path.
#
# ⛔ EVERY PROBE INVOCATION IN THIS FILE CONTROLS ITS CWD. Read `from_neutral` before adding an arm:
# an arm that runs the probe from the suite's own cwd measures whatever checkout the SUITE lives in
# (see A26 and the incident it pins), and a suite whose greenness depends on the box is not evidence.
#
# ── MUTATION ────────────────────────────────────────────────────────────────────────────────────
# Every count below is what THIS file printed, measured by running it. Two mutations, because two
# different properties are pinned and they redden different arms:
#
# (M1) re-emit the pre-answer hang as the WARN-side reason — i.e. restore this arm:
#        if [ "$A_KILLED" -eq 1 ]; then last=no-return; else last=no-answer; fi
#      become
#        last=no-answer
#      (the first cut's behaviour, where a process killed at the bound was reported `no-answer`) —
#      A10 goes red with `FAIL A10 names the pre-answer hang expected 'why=no-return' in the verdict
#      line, got: …why=no-answer…`, and A12's reading assertion follows it. Counts are in the
#      `cell-lane-preflight:` footer of the run.
# (M2) refuse a hang on ONE sample (drop the retry): A11 goes red — a single slow sample would refuse
#      a working box.
# (M3) read the count WITHOUT the fetch's status (drop the `wait`/`fetch_rc` guard and read `rev-list`
#      unconditionally — the first cut's shape): A18 goes red, `expected 'behind=unknown' … got:
#      …behind=0…`. That is the mutation that matters, because it makes the gate publish a number it
#      never measured, and it is invisible in production right up to the moment a stale base lands work.
# (M4) fetch with `origin main` instead of the explicit `+refs/heads/main:refs/remotes/origin/main`
#      destination: A25 goes red on a checkout whose `remote.origin.fetch` is unset (`behind=0` on a
#      3-behind box). Measured on that fixture before the destination was made explicit.
# (M5) drop `$PWD` from the default candidate list: A21 goes red (`repo=none`). Drop the cell paths:
#      A22 goes red. Read `$HOME` bare again: A23 goes red on the MISSING FIELD, not on a wrong value.
# (M6) drop the `cd "$NEUTRAL" &&` from `from_neutral` (an arm inherits the caller's cwd again — the
#      CI red this file shipped once): A26 goes red, and with the stale fixture as the caller's cwd
#      A13 goes red too (`expected exit 0, got 3 … why=stale-code … behind=60`).
# (M7) `-gt` → `-ge` on the threshold comparison: A27 goes red (`behind == max_behind` refuses).
#      Measured: pre-A27 that edit left the suite 85/0 green.
# (M8) drop the `role=` scoping and refuse on the number alone (`if [ "$FRESH_BEHIND" -gt "$MAX_BEHIND" ]`,
#      the pre-fix shape): A28 goes red with `expected exit 0, got 3 … why=stale-code`. That is the
#      deadlock the fixer population lives with, made executable.
# (M9) drop the `git rev-parse --show-toplevel` arm from `resolve_repo` (the pre-fix shape): A29 goes
#      red (`expected … repo=repo, got: reason=not-a-checkout`) while A30 STAYS GREEN — which is the
#      point of having both, since the two arms have opposite expectations for the same code.
# (M10) delete the lock-class retry (`[ "$att" -lt 3 ] && grep -qE 'cannot lock ref…'`): A31 goes red
#      (`expected 'behind=3', got: behind=unknown reason=fetch-failed`). Make it retry on ANY non-zero
#      fetch instead: A32 goes red (`expected fetch_attempts=1`, got 2) — the two arms together pin both
#      the retry AND its bound.
# ⚠️ THE EARLIER HEADER ON THIS FILE NAMED A DIFFERENT MUTATION WITH COUNTS THAT BELONGED TO A THIRD
# ONE (review of #2991, P2, reproduced by the reviewer). The old counts are deleted rather than
# restated: a number that does not reproduce under the mutation it names is a claim about process
# with no artifact behind it, and the reviewer re-derived it in one run.
#
# Run: bash scripts/orchestrator-harness/cell-lane-preflight.test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TARGET="$HERE/cell-lane-preflight.sh"
[ -f "$TARGET" ] || { echo "cannot find $TARGET" >&2; exit 1; }
# ⛔ Isolate from the host box's keys.env / pi-keys.env (#3672/#5051): preflight now honours $ENV_FILE /
# $CELL_HOME/keys.env / $HOME/{pi-,}keys.env. The arms that exercise those seams set them explicitly
# (A39, A40, A41); every other arm must not inherit the runner's.
unset ENV_FILE PI_LANE_PROVIDER PI_LANE_MODEL CELL_HOME

PASS=0 FAIL=0
ok()   { PASS=$((PASS+1)); printf 'ok   %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$*"; }
# assert_has <label> <needle> <haystack>
assert_has() {
  case "$3" in
    *"$2"*) ok "$1" ;;
    *) bad "$1 expected '$2' in the verdict line, got: $3" ;;
  esac
}
# assert_not_has <label> <needle> <haystack>
assert_not_has() {
  case "$3" in
    *"$2"*) bad "$1 must NOT contain '$2', got: $3" ;;
    *) ok "$1" ;;
  esac
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/clp-test.XXXXXX")" || exit 1
trap 'rm -rf "$WORK"' EXIT

# ── stub builders ────────────────────────────────────────────────────────────────────────────────
_clp_shq() { local s="${1:-}" q="'"; printf "'%s'" "${s//$q/$q\\$q$q}"; }

# make_stub <dir> <mode>; writes <dir>/bin/pi
make_stub() {
  local d="$1" mode="$2"
  mkdir -p "$d/bin"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'd=%s\n' "$(_clp_shq "$d")"
    printf 'mode=%s\n' "$(_clp_shq "$mode")"
    cat <<'STUB'
case "$1" in --version) echo "9.9.9-stub"; exit 0 ;; esac
echo "$@" >>"$d/invocations"
echo "stub-home=$HOME"
# 4 KB of extension banner, like every box emits in the first 1-2 s
i=0; while [ $i -lt 60 ]; do echo "[stub-extension] banner line $i — nothing to do with the answer"; i=$((i+1)); done
case "$mode" in
  answer)        echo "PF_OK_4f2c"; exit 0 ;;
  answer-noret)  echo "PF_OK_4f2c"; sleep 600; exit 0 ;;
  silent)        exit 0 ;;
  silent-hang)   sleep 600; exit 0 ;;
  answer-fail)   echo "PF_OK_4f2c"; exit 7 ;;
  # hangs before the answer on the FIRST sample, fails fast on the second: a blip that wore a hang's
  # shape once. The counter lives in the stub's own directory, so arms cannot contaminate each other.
  hang-then-fail)
      f="$d/count"; n=$(cat "$f" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$f"
      [ "$n" -gt 1 ] && { echo "connection reset" >&2; exit 1; }
      sleep 600; exit 0 ;;
  # spawns a CHILD, then hangs: the shape a real `pi` has (tool/extension children), and the one the
  # orphan leak was measured in.
  child-hang)    sleep 3131 & echo "started child $!"; sleep 600; exit 0 ;;
esac
STUB
  } >"$d/bin/pi"
  chmod +x "$d/bin/pi"
}
# make_keys <dir> [extra-line]
make_keys() {
  local d="$1" extra="${2:-}"
  {
    echo 'export DEEPSEEK_API_KEY=sk-stub-0000000000000000000000000'
    [ -n "$extra" ] && echo "$extra"
  } >"$d/keys.env"
  chmod 600 "$d/keys.env"
}
# run_gate <dir> <bound> [extra args…] -> sets RC and OUT
# ⛔ THE PROBE RUNS FROM `<dir>`, NOT FROM WHATEVER CWD THE SUITE WAS STARTED IN (this change's review,
# P1-1). The staleness reading resolves `$PWD` as a candidate, so an arm launched from the repo root
# measured the CHECKOUT THE SUITE LIVES IN — a real network fetch per arm, and an `ok` line whose
# `behind=` depended on the box. `<dir>` holds no `.git`, so these arms take the documented
# "no checkout to measure" path deterministically, which is what they are about (the capability read).
# ⛔ AND `<dir>` HOLDING NO `.git` IS NOT ENOUGH — THE NAME MUST BE GIVEN, NOT MERELY THE CWD (this
# change's review, P1-2). `resolve_repo` falls through to the ABSOLUTE literals `/tmp/cell-ai` and
# `/tmp/cell-t3` (`cell-lane-preflight.sh:234`), which exist on EVERY cell (`docs/ops/disk-consumers.md`
# :31-33,42,46). Unsetting `CELL_HOME` drops only that one candidate, so on a cell these arms resolved a
# LIVE production checkout: A1/A7 red whenever it is >MAX_BEHIND behind (the measured state of the boxes
# this change is about), plus a real network `git fetch` of that checkout as a side effect of running a
# test — against this file's "local-path remotes only, no network" contract. Naming the non-checkout
# forces `resolve_repo`'s FIRST arm (`cell-lane-preflight.sh:226-231`), which returns `reason=not-a-checkout`
# for the name it was given and never reaches a literal on any host. A19 pins that path independently.
run_gate() {
  local d="$1" bound="$2"; shift 2
  OUT="$( cd "$d" && env -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
          -u CELL_PREFLIGHT_MAX_BEHIND -u CELL_PREFLIGHT_FETCH_BOUND \
          CELL_PREFLIGHT_REPO="$d/no-checkout" \
          PATH="$d/bin:$PATH" HOME="$d/home" bash "$TARGET" --keys "$d/keys.env" --bound "$bound" "$@" 2>&1)"
  RC=$?
}
mkdir -p "$WORK/home"

# ── staleness fixtures (#3932) ──────────────────────────────────────────────────────────────────
# "How far behind origin/main is this checkout" can only be answered by git, so these arms build real
# repositories: a bare origin, a clone of it, and commits pushed to origin AFTER the clone (so the
# clone is exactly N behind until it fetches). Every remote is a local path — no network.
# ⛔ The clones are created in sync and then upstream is advanced, so an arm can make the local
# `origin/main` ref STALE on purpose (A18): that is the shape a failed fetch leaves behind, and it is
# the one that makes an unconditional `rev-list` look like a measurement.
g() { git -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false \
         -c tag.gpgsign=false -c init.defaultBranch=main "$@"; }
mk_ahead() { # mk_ahead <dir> <n> → n more commits on upstream's main, pushed
  local d="$1" n="${2:-0}" i=0
  while [ "$i" -lt "$n" ]; do
    i=$((i+1))
    g -C "$d/up" commit -q --allow-empty -m "ahead $i" || return 1
  done
  [ "$n" -eq 0 ] || g -C "$d/up" push -q origin main || return 1
  return 0
}
mk_repo() { # mk_repo <dir> <n-ahead> → <dir>/repo is <n-ahead> commits behind its origin/main
  local d="$1" n="${2:-0}"
  mkdir -p "$d" || return 1
  g init -q --bare "$d/origin.git" || return 1
  g -C "$d/origin.git" symbolic-ref HEAD refs/heads/main || return 1
  g init -q "$d/up" || return 1
  g -C "$d/up" symbolic-ref HEAD refs/heads/main || return 1
  g -C "$d/up" remote add origin "$d/origin.git" || return 1
  g -C "$d/up" commit -q --allow-empty -m init || return 1
  g -C "$d/up" push -q origin main || return 1
  g clone -q "$d/origin.git" "$d/repo" || return 1
  mk_ahead "$d" "$n"
}
unreachable_remote() { # the clone keeps its last-fetched origin/main; every further fetch fails
  g -C "$1/repo" remote set-url origin "$1/does-not-exist.git"
}
# run_gate_in <cwd> <dir> <bound> [VAR=value …] → RC and OUT, the probe running FROM <cwd>
run_gate_in() {
  local cwd="$1" d="$2" bound="$3"; shift 3
  OUT="$( cd "$cwd" && env -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS -u CELL_PREFLIGHT_REPO \
          -u CELL_PREFLIGHT_MAX_BEHIND -u CELL_PREFLIGHT_FETCH_BOUND \
          PATH="$d/bin:$PATH" HOME="$d/home" "$@" \
          bash "$TARGET" --keys "$d/keys.env" --bound "$bound" 2>&1)"
  RC=$?
}
# run_gate_cell <dir> <bound> [VAR=value …] → RC and OUT, extra env threaded through `env`
run_gate_cell() {
  local d="$1" bound="$2"; shift 2
  run_gate_in "$d" "$d" "$bound" "$@"
}
# ── THE CWD CONTROL FOR EVERY PROBE INVOCATION THAT IS NOT ONE OF THE THREE HELPERS ABOVE ────────
# ⛔ A DIRECT `bash "$TARGET"` INHERITS THE CWD THE SUITE WAS STARTED IN, AND `resolve_repo` TRIES
# `$PWD` FIRST — so such an arm measures the checkout the SUITE lives in. That is not cosmetic on
# either side of it: `bash-suites (7)` went RED on a runner whose checkout was 2024 commits behind
# (`FAIL A13 expected exit 0, got 3 … why=stale-code … repo=agent-infra behind=2024 max_behind=50`,
# reproduced from a fixture clone 60 behind), and every such arm made the suite `git fetch` — and, via
# the harness that keeps a checkout synced, `git pull` — a LIVE worktree as a side effect of running a
# test. `$NEUTRAL` holds no `.git`, and it is deliberately NOT under any fixture that has one, so an
# arm routed here takes the documented "no checkout to measure" path deterministically.
# Arms that need the staleness read to be POSITIVE name a fixture through `CELL_PREFLIGHT_REPO`
# (A13), which short-circuits the candidate list entirely — so no arm can reach a live path on a cell
# either. `from_neutral <cmd…>` sets RC and OUT.
NEUTRAL="$WORK/neutral"
mkdir -p "$NEUTRAL"
from_neutral() { OUT="$( cd "$NEUTRAL" && "$@" 2>&1 )"; RC=$?; }

# ── A1: answer + return → ok ────────────────────────────────────────────────────────────────────
make_stub "$WORK/a1" answer; make_keys "$WORK/a1"
run_gate "$WORK/a1" 20
[ "$RC" -eq 0 ] && ok "A1 exit 0 on a capable box" || bad "A1 expected exit 0, got $RC: $OUT"
assert_has "A1 verdict" "LANE_CAPABILITY=ok" "$OUT"
assert_has "A1 carries answered_ms" "answered_ms=" "$OUT"
assert_has "A1 carries returned_ms" "returned_ms=" "$OUT"

# ── A2: answer, then never return → exit-hang ──────────────────────────────────────────────────
make_stub "$WORK/a2" answer-noret; make_keys "$WORK/a2"
run_gate "$WORK/a2" 3
[ "$RC" -eq 3 ] && ok "A2 exit 3 (a gate verdict) on an exit-hanging box" || bad "A2 expected exit 3, got $RC: $OUT"
assert_has "A2 names the exit hang" "why=exit-hang" "$OUT"
assert_has "A2 proves the request resolved" "answered_ms=" "$OUT"
assert_not_has "A2 is never reported ok" "LANE_CAPABILITY=ok" "$OUT"

# ── A3: nothing answers → no-answer, and it retried ────────────────────────────────────────────
make_stub "$WORK/a3" silent; make_keys "$WORK/a3"
run_gate "$WORK/a3" 2
[ "$RC" -eq 3 ] && ok "A3 exit 3 on a box that never answers" || bad "A3 expected exit 3, got $RC: $OUT"
assert_has "A3 names the stall" "why=no-answer" "$OUT"
assert_has "A3 pins the retry (a transient blip must not refuse a wave)" "attempts=2" "$OUT"
# A3b: a banner-heavy, answer-free box is A3's class, never `ok` (the first-cut artifact)
assert_not_has "A3/A8 banners are not an answer" "LANE_CAPABILITY=ok" "$OUT"

# ── A4: answered, exited non-zero → call-failed ────────────────────────────────────────────────
make_stub "$WORK/a4" answer-fail; make_keys "$WORK/a4"
run_gate "$WORK/a4" 20
[ "$RC" -eq 3 ] && ok "A4 exit 3 when the call fails" || bad "A4 expected exit 3, got $RC: $OUT"
assert_has "A4 names the failed call" "why=call-failed" "$OUT"
assert_not_has "A4 is never reported ok" "LANE_CAPABILITY=ok" "$OUT"

# ── A5: no key anywhere → CANNOT MEASURE ──────────────────────────────────────────────────────
make_stub "$WORK/a5" answer
mkdir -p "$WORK/a5/home"
from_neutral env -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u ENV_FILE -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  CELL_PREFLIGHT_REPO="$WORK/a5/no-checkout" \
  PATH="$WORK/a5/bin:$PATH" HOME="$WORK/a5/home" bash "$TARGET" --bound 5
[ "$RC" -eq 2 ] && ok "A5 exit 2 when nothing can be measured" || bad "A5 expected exit 2, got $RC: $OUT"
assert_has "A5 names the unreadable keys" "why=keys-unreadable" "$OUT"

# ── A6: pi absent → CANNOT MEASURE ────────────────────────────────────────────────────────────
mkdir -p "$WORK/a6/bin"; make_keys "$WORK/a6"
from_neutral env -u DEEPSEEK_API_KEY -u CELL_HOME -u ENV_FILE -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  CELL_PREFLIGHT_REPO="$WORK/a6/no-checkout" \
  PATH="$WORK/a6/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  HOME="$WORK/a6/home" bash "$TARGET" --keys "$WORK/a6/keys.env" --bound 5
case "$RC" in
  2) ok "A6 exit 2 when pi is absent" ;;
  0) bad "A6 must not pass a box with no pi: $OUT" ;;
  *) [ "$(printf '%s' "$OUT" | grep -c 'why=pi-missing')" -ge 1 ] && ok "A6 names the missing pi (exit $RC)" || bad "A6 expected why=pi-missing, got: $OUT" ;;
esac

# ── A7: the keys file must not leak HOME (or anything else) into this process ──────────────────
make_stub "$WORK/a7" answer; make_keys "$WORK/a7" 'export HOME=/nonexistent/from-keys-env'
run_gate "$WORK/a7" 20
[ "$RC" -eq 0 ] && ok "A7 a keys file that sets HOME does not break the measurement" || bad "A7 expected exit 0, got $RC: $OUT"
case "$OUT" in
  *"/nonexistent/from-keys-env"*) bad "A7 the keys file's HOME leaked into the probe: $OUT" ;;
  *) ok "A7 the keys file's HOME did not leak" ;;
esac

# ── A9: usage refusals are explicit, never a silent default ───────────────────────────────────
from_neutral bash "$TARGET" --bound zero
[ "$RC" -eq 2 ] && ok "A9 a non-numeric --bound is refused" || bad "A9 expected exit 2, got $RC: $OUT"

# ── A10: hangs BEFORE the answer → no-return (the permanent pre-answer failure) ────────────────
# ⛔ `--quiet` HERE ON PURPOSE: the WARN-side word appears in the operator HINT this file prints on
# stderr ("a box that FAILS FAST reports why=no-answer instead"), so the assertion below greps the
# verdict line alone. The hint is asserted separately by A10b.
make_stub "$WORK/a10" silent-hang; make_keys "$WORK/a10"
run_gate "$WORK/a10" 2 --quiet
[ "$RC" -eq 3 ] && ok "A10 exit 3 on a box that hangs before it ever answers" || bad "A10 expected exit 3, got $RC: $OUT"
assert_has "A10 names the pre-answer hang" "why=no-return" "$OUT"
assert_has "A10 carries the reading (still alive at the bound)" "alive_at=2s" "$OUT"
assert_has "A10 required the hang to REPEAT before refusing" "attempts=2" "$OUT"
assert_not_has "A10 is never the WARN-side reason (that would be dispatched for ever)" "why=no-answer" "$OUT"
# A10b: without --quiet the operator is told the two owners and the one comparison that separates them
run_gate "$WORK/a10" 2
assert_has "A10b names BOTH owners of a pre-answer hang" "TWO owners" "$OUT"

# ── A11: a hang that does NOT repeat is a blip, not a property ─────────────────────────────────
make_stub "$WORK/a11" hang-then-fail; make_keys "$WORK/a11"
run_gate "$WORK/a11" 2 --attempts 2
[ "$RC" -eq 3 ] && ok "A11 exit 3 (a gate verdict) when only the FIRST sample hung" || bad "A11 expected exit 3, got $RC: $OUT"
assert_has "A11 the LAST sample decides: a fast failure is the transient arm" "why=no-answer" "$OUT"
assert_not_has "A11 did not refuse a box that failed fast once the sample repeated" "why=no-return" "$OUT"

# ── A12: the probe kills the GROUP, not the leader (#2163) ─────────────────────────────────────
make_stub "$WORK/a12" child-hang; make_keys "$WORK/a12"
run_gate "$WORK/a12" 2
assert_has "A12 the pre-answer hang is named" "why=no-return" "$OUT"
sleep 1
if pgrep -f 'sleep 3131' >/dev/null 2>&1; then
  bad "A12 the probe left a CHILD alive (pgrep -f 'sleep 3131') — the controller re-probes every cycle, so this accumulates on the sick box"
  pkill -f 'sleep 3131' 2>/dev/null || true
else
  ok "A12 the group kill reached the child the probe spawned (no orphan)"
fi

# ── A13: the credential follows --provider, not a hardcoded deepseek variable ─────────────────
# ⛔ THIS ARM IS THE ONE CI WENT RED ON, AND ONLY BECAUSE IT DID NOT CONTROL ITS CWD (see A26): the
# probe answered, then read `$PWD` for the staleness field, and the runner's checkout was 2024 commits
# behind — so a GREEN capability reading became a `why=stale-code` refusal. It names its OWN current
# checkout now: the reading is still exercised (`behind=0` below), no live path is reachable, and the
# verdict no longer depends on where the suite was launched.
make_stub "$WORK/a13" answer; mkdir -p "$WORK/a13/home"
mk_repo "$WORK/a13" 0 || bad "A13 fixture: could not build a git repo"
echo 'export VENICE_API_KEY=sk-venice-stub' >"$WORK/a13/keys.env"; chmod 600 "$WORK/a13/keys.env"
from_neutral env -u DEEPSEEK_API_KEY -u VENICE_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  CELL_PREFLIGHT_REPO="$WORK/a13/repo" PATH="$WORK/a13/bin:$PATH" \
  HOME="$WORK/a13/home" bash "$TARGET" --keys "$WORK/a13/keys.env" --provider venice \
  --model deepseek-v4-flash --bound 10
[ "$RC" -eq 0 ] && ok "A13 a venice lane on a box holding only VENICE_API_KEY is measurable" || bad "A13 expected exit 0, got $RC: $OUT"
assert_has "A13 reports the provider it actually measured" "model=venice/" "$OUT"
assert_has "A13 ...and a CAPABLE box is never refused on where the suite was launched" "LANE_CAPABILITY=ok" "$OUT"
assert_not_has "A13 ...never the caller's checkout as a refusal" "why=stale-code" "$OUT"

# ── A14: an empty model id is a MISCONFIGURATION, not an absent answer ─────────────────────────
from_neutral bash "$TARGET" --model "" --bound 5
[ "$RC" -eq 2 ] && ok "A14 an empty --model exits 2" || bad "A14 expected exit 2, got $RC: $OUT"
assert_has "A14 names the misconfiguration" "why=misconfigured" "$OUT"
assert_not_has "A14 is never reported as a network arm" "why=no-answer" "$OUT"

# ── A15: a USAGE error must EMIT A VERDICT, because the caller decides from the line (follow-up to
# #2991, P2, measured). `die_usage` used to exit 2 with a stderr message and NOTHING on stdout, so
# the caller's "no verdict" arm WARNed and proceeded: `LANE_PREFLIGHT_BOUND=45s` measured
# `probe rc=2 stdout=<>` and then `run_agent rc=0, agent launched`. Against this file's own EXIT
# table ("2 CANNOT MEASURE — EVERY caller must refuse too"). A refusal that cannot be read is an
# inert refusal, so the assertion is on the LINE, not on the exit code: the code was always 2.
from_neutral bash "$TARGET" --quiet --bound 45s
[ "$RC" -eq 2 ] && ok "A15 a non-numeric --bound still exits 2 (CANNOT MEASURE)" || bad "A15 expected exit 2, got $RC: $OUT"
assert_has "A15 ...but it now carries a READABLE verdict on stdout" "LANE_CAPABILITY=refused why=usage" "$OUT"
assert_has "A15 ...with the reading that caused it, not a bare 'invalid'" "usage-error=--bound" "$OUT"
assert_not_has "A15 ...and it is never confused with the transient arm" "why=no-answer" "$OUT"
# The unknown-argument path is the one PRODUCTION hits: a consumer newer than this helper passes a flag
# this copy predates. It must be readable for the same reason.
from_neutral bash "$TARGET" --quiet --line
[ "$RC" -eq 2 ] && ok "A15 an unknown argument exits 2" || bad "A15 expected exit 2, got $RC: $OUT"
assert_has "A15 ...and is readable as a refusal too (helper/consumer skew)" "why=usage" "$OUT"
assert_has "A15 ...naming the argument it rejected" "usage-error=unknown argument: --line" "$OUT"
# `-h` must NOT become a refusal: it is the one path that exits before measuring on purpose.
from_neutral bash "$TARGET" --help
[ "$RC" -eq 0 ] && ok "A15 --help still exits 0 and is not a refusal" || bad "A15 --help exited $RC"
assert_not_has "A15 ...emitting no verdict at all" "LANE_CAPABILITY" "$OUT"

# ── A16–A20: CODE STALENESS IS A READINESS FIELD (#3932) ───────────────────────────────────────
# The measured defect: all five cells were 496–7093 commits behind origin/main and every one emitted
# `LANE_CAPABILITY=ok`, because the gate only ever asked whether a model call could complete.

# A16 — a CURRENT checkout still passes, and says how it knows.
make_stub "$WORK/a16" answer; make_keys "$WORK/a16"
mk_repo "$WORK/a16" 0 || bad "A16 fixture: could not build a git repo (git missing?)"
run_gate_cell "$WORK/a16" 20 CELL_PREFLIGHT_REPO="$WORK/a16/repo" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A16 a current checkout is still READY (exit 0)" || bad "A16 expected exit 0, got $RC: $OUT"
assert_has "A16 verdict" "LANE_CAPABILITY=ok" "$OUT"
assert_has "A16 carries the measurement it made" "behind=0" "$OUT"

# A17 — a stale checkout REFUSES, and the refusal carries the distance. THIS IS #3932.
make_stub "$WORK/a17" answer; make_keys "$WORK/a17"
mk_repo "$WORK/a17" 3 || bad "A17 fixture: could not build a git repo"
run_gate_cell "$WORK/a17" 20 CELL_PREFLIGHT_REPO="$WORK/a17/repo" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 3 ] && ok "A17 a stale checkout exits 3 (a gate verdict, like every other refusal)" \
                || bad "A17 expected exit 3, got $RC: $OUT"
assert_has "A17 names the staleness" "why=stale-code" "$OUT"
assert_has "A17 carries the distance it measured" "behind=3" "$OUT"
# ⛔ AND SAYS WHAT IT MEASURED: a BASE. The refusal is scoped to bases (`role=branch` is reported, never
# refused — see A28), so the line has to state the role the threshold was applied to, or an operator
# reading `why=stale-code` cannot tell which population they are being told about (review of
# 38f24c074, P1).
assert_has "A17 ...and names the role it refused: a BASE, which is what the threshold is calibrated for" "role=base" "$OUT"
assert_has "A17 carries the threshold it applied" "max_behind=2" "$OUT"
assert_not_has "A17 is never reported ok (the defect this closes)" "LANE_CAPABILITY=ok" "$OUT"
assert_has "A17 tells the operator the remedy" "Advance the checkout" "$OUT"
# A17b — and the SAME repo at a higher threshold is READY: the arm pins the threshold, not "any repo
# refuses", which would be a gate that fails the fleet instead of protecting it.
run_gate_cell "$WORK/a17" 20 CELL_PREFLIGHT_REPO="$WORK/a17/repo" CELL_PREFLIGHT_MAX_BEHIND=5
[ "$RC" -eq 0 ] && ok "A17b the same stale checkout is READY under a threshold it satisfies" \
                || bad "A17b expected exit 0 at max_behind=5, got $RC: $OUT"
assert_has "A17b still reports the distance" "behind=3" "$OUT"

# A18 — a fetch that FAILS is `unknown`, never the count left behind by the last successful fetch.
# The clone's origin/main is 0 behind (it was cloned in sync), upstream is now 3 ahead, and the remote
# is unreachable — so the ONLY count available locally is a stale 0. Publishing it would declare a
# 3-behind (in production: 500-behind) box READY on the strength of a ref nobody refreshed.
make_stub "$WORK/a18" answer; make_keys "$WORK/a18"
mk_repo "$WORK/a18" 0 || bad "A18 fixture: could not build a git repo"
mk_ahead "$WORK/a18" 3
unreachable_remote "$WORK/a18"
run_gate_cell "$WORK/a18" 20 CELL_PREFLIGHT_REPO="$WORK/a18/repo" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A18 an unanswerable network read is a WARN, not a refusal (exit 0)" \
                || bad "A18 expected exit 0, got $RC: $OUT"
assert_has "A18 says the reading is unknown" "behind=unknown" "$OUT"
assert_not_has "A18 never publishes an unrefreshed ref as a measurement" "behind=0" "$OUT"
assert_not_has "A18 does not refuse on a number it did not measure" "why=stale-code" "$OUT"
# ⛔ AND IT MUST NOT BUY ITSELF A RETRY (A31/A32): the lock-race retry is scoped to the CONCURRENCY
# class, so an unreachable remote reports ONE attempt. Retrying every failure would spend two more
# `CELL_PREFLIGHT_FETCH_BOUND`s of the spawn path's wall clock on a box whose network is simply down.
assert_has "A18 ...and spends exactly ONE fetch attempt on a failure that is not a lock race" "fetch_attempts=1" "$OUT"

# A19 — nothing to measure is REPORTED, never refused (the CI/dev path every other arm here takes).
make_stub "$WORK/a19" answer; make_keys "$WORK/a19"; mkdir -p "$WORK/a19/home"
run_gate_cell "$WORK/a19" 20 CELL_PREFLIGHT_REPO="$WORK/a19/no-such-checkout" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A19 a box with no checkout to measure is still READY (exit 0)" \
                || bad "A19 expected exit 0, got $RC: $OUT"
assert_has "A19 says there was no repo" "repo=none" "$OUT"
assert_has "A19 says the reading is unknown" "behind=unknown" "$OUT"

# A20 — a non-numeric threshold is a MISCONFIGURATION, not a silent `ok`. `[ "$n" -gt "abc" ]` returns
# FALSE, so an unvalidated bound is an inert enforcer: the staleness refusal could never fire again.
from_neutral env CELL_PREFLIGHT_MAX_BEHIND=lots bash "$TARGET" --quiet --bound 5
[ "$RC" -eq 2 ] && ok "A20 a non-numeric CELL_PREFLIGHT_MAX_BEHIND exits 2" || bad "A20 expected exit 2, got $RC: $OUT"
assert_has "A20 ...naming the variable it rejected" "CELL_PREFLIGHT_MAX_BEHIND" "$OUT"
assert_not_has "A20 ...instead of reading ok on an unappliable bound" "LANE_CAPABILITY=ok" "$OUT"

# ── A21–A25: THE DEFAULT RESOLUTION, THE CELL LAYOUT, `HOME`, AND A NAMED CHECKOUT ───────────────
# ⛔ THE ARMS ABOVE ALL NAME THE CHECKOUT, so none of them could see that the DEFAULT resolved nothing
# on the boxes the reading was measured on (this change's review, P1-1). Every arm below is RED on the
# pre-fix code, and the mutation list says which edit makes which one red.

# A21 — the checkout the probe is RUNNING IN is the base a lane will build on, and it is measured with
# NOTHING named in the environment.
make_stub "$WORK/a21" answer; make_keys "$WORK/a21"
mk_repo "$WORK/a21" 0 || bad "A21 fixture: could not build a git repo"
run_gate_in "$WORK/a21/repo" "$WORK/a21" 20 CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A21 a current checkout at \$PWD is READY with nothing named in the env" \
                || bad "A21 expected exit 0, got $RC: $OUT"
assert_has "A21 the default resolution FOUND the checkout the lane will build on" "repo=repo" "$OUT"
assert_has "A21 ...and measured it" "behind=0" "$OUT"

# A22 — the CELL layout, which is the one that matters: `HOME=/tmp/cell-home` holds no checkout and the
# tortoise/agent-infra checkouts are `/tmp/cell-t3` and `/tmp/cell-ai` (docs/ops/disk-consumers.md),
# resolved by `cell-install.sh` / `ci_runner_fleet.sh` through `${CELL_HOME}`. The probe runs from a
# NEUTRAL cwd, so the cell path is the only way it can find this checkout.
# ⛔ AND THE ARM IS HERMETIC NOW, WHICH IS WHY `${CELL_HOME}/agent-infra` OUTRANKS THE `/tmp/cell-*`
# LITERALS in `resolve_repo` (this change's review, P2-3, measured). With the literals first, this arm
# resolved the LIVE `/tmp/cell-ai` on a cell — red for a value that is CORRECT there, and `git fetch`-ing
# a production checkout from inside a suite. The fixture below can now only be beaten by `$PWD` (which
# holds no `.git` here), so the arm proves the cell-layout candidate while being provably unable to reach
# a live path on any host.
make_stub "$WORK/a22" answer; make_keys "$WORK/a22"
mk_repo "$WORK/a22/src" 0 || bad "A22 fixture: could not build a git repo"
mkdir -p "$WORK/a22/cellhome"
cp -a "$WORK/a22/src/repo" "$WORK/a22/cellhome/agent-infra" || bad "A22 fixture: could not place the cell checkout"
run_gate_in "$WORK/a22" "$WORK/a22" 20 CELL_HOME="$WORK/a22/cellhome" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A22 the cell layout (\$CELL_HOME/agent-infra, HOME has no checkout) is MEASURED" \
                || bad "A22 expected exit 0, got $RC: $OUT"
assert_has "A22 ...the cell path is in the default candidate list" "repo=agent-infra" "$OUT"
assert_has "A22 ...and carries its distance" "behind=0" "$OUT"
assert_not_has "A22 ...and it never falls through to a hard-coded /tmp/cell-* literal (a live production checkout on a cell)" "repo=cell-ai" "$OUT"

# A23 — `HOME` UNSET: the reading must still be ON THE LINE. Pre-fix the bare `$HOME/tortoise` aborted
# under `set -u` inside `$( )`, so `FRESHNESS` came back EMPTY and the `ok` line carried no `repo=` and
# no `behind=` at all — the readiness field disappeared rather than saying `unknown`, against this
# file's own contract that the output is one line and always carries what it read.
# ⛔ IT NO LONGER ASSERTS `repo=none`, BECAUSE THAT ASSERTION WAS ABOUT THE HOST, NOT ABOUT `$HOME` (this
# change's review, P2-3, measured). With `HOME` unset and nothing named, the DEFAULT LIST is walked — and
# on a cell that list reaches the LIVE `/tmp/cell-ai`, so the arm read `repo=cell-ai` (red for a correct
# value) while `git fetch`-ing a production checkout. The fixture below names, through `CELL_HOME`, a
# checkout this arm OWNS and that has no `origin` (so the fetch cannot reach anything and the distance is
# honestly `unknown`); `CELL_HOME` outranks the `/tmp/cell-*` literals, so no live path is reachable here.
# ⛔ AND IT STILL CARRIES THE BARE-`$HOME` MUTATION: a `for cand in … "$HOME/x"` word list is expanded
# BEFORE the first iteration, so putting the abort back reddens this arm (the field vanishes) no matter
# which candidate would have won — the mutation is not weakened by giving the arm a fixture.
make_stub "$WORK/a23" answer; make_keys "$WORK/a23"
mk_repo "$WORK/a23/src" 0 || bad "A23 fixture: could not build a git repo"
g -C "$WORK/a23/src/repo" remote remove origin || bad "A23 fixture: could not drop the remote"
mkdir -p "$WORK/a23/cellhome"
cp -a "$WORK/a23/src/repo" "$WORK/a23/cellhome/agent-infra" || bad "A23 fixture: could not place the cell checkout"
OUT="$( cd "$WORK/a23" && env -u HOME -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
        -u CELL_PREFLIGHT_REPO -u CELL_PREFLIGHT_MAX_BEHIND -u CELL_PREFLIGHT_FETCH_BOUND \
        CELL_HOME="$WORK/a23/cellhome" \
        PATH="$WORK/a23/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        bash "$TARGET" --keys "$WORK/a23/keys.env" --quiet --bound 20 2>&1)"; RC=$?
[ "$RC" -eq 0 ] && ok "A23 a box with no \$HOME is still measurable (exit 0)" || bad "A23 expected exit 0, got $RC: $OUT"
assert_has "A23 ...and the readiness field is STILL on the line (it used to vanish)" "behind=" "$OUT"
assert_has "A23 ...naming the checkout it resolved, rather than reporting nothing at all" "repo=agent-infra" "$OUT"
assert_not_has "A23 ...and it never reaches a hard-coded /tmp/cell-* literal (a live production checkout on a cell)" "repo=cell-ai" "$OUT"

# A24 — `--repo` names the checkout (the caller already knows it), and a NAME THAT IS NOT A CHECKOUT IS
# REPORTED. The second half is the one a guess would hide: `$PWD` here IS a valid checkout, so a
# resolution that fell through to it would answer a question nobody asked.
make_stub "$WORK/a24" answer; make_keys "$WORK/a24"
mk_repo "$WORK/a24" 3 || bad "A24 fixture: could not build a git repo"
OUT="$( cd "$WORK/a24" && env -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS -u CELL_PREFLIGHT_REPO \
        PATH="$WORK/a24/bin:$PATH" HOME="$WORK/a24/home" CELL_PREFLIGHT_MAX_BEHIND=2 \
        bash "$TARGET" --keys "$WORK/a24/keys.env" --repo "$WORK/a24/repo" --bound 20 2>&1)"; RC=$?
[ "$RC" -eq 3 ] && ok "A24 --repo names the checkout, and a stale one REFUSES (exit 3)" || bad "A24 expected exit 3, got $RC: $OUT"
assert_has "A24 ...carrying the distance from the named checkout" "behind=3" "$OUT"
OUT="$( cd "$WORK/a24/repo" && env -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS -u CELL_PREFLIGHT_REPO \
        PATH="$WORK/a24/bin:$PATH" HOME="$WORK/a24/home" CELL_PREFLIGHT_MAX_BEHIND=2 \
        bash "$TARGET" --keys "$WORK/a24/keys.env" --repo "$WORK/a24/no-such-checkout" --quiet --bound 20 2>&1)"; RC=$?
assert_has "A24b a NAMED path that is not a checkout is REPORTED as such" "reason=not-a-checkout" "$OUT"
assert_not_has "A24b ...and is never silently replaced by \$PWD, which here IS a valid checkout" "repo=repo" "$OUT"

# A25 — THE FETCH'S DESTINATION IS EXPLICIT, AND THAT IS NOT REDUNDANT. `git fetch origin main` refreshes
# `refs/remotes/origin/main` only by git's OPPORTUNISTIC UPDATE, which requires a configured
# `remote.origin.fetch` mapping `main`. A checkout without one takes the fetch, exits 0, leaves
# `origin/main` at the clone's stale value — and the gate then prints a count it never measured. Built
# here exactly that way, so the arm is RED on a plain `git fetch origin main` (measured: it read
# `behind=0` on a checkout that was 3 commits behind).
make_stub "$WORK/a25" answer; make_keys "$WORK/a25"
mk_repo "$WORK/a25" 3 || bad "A25 fixture: could not build a git repo"
if g -C "$WORK/a25/repo" config --unset-all remote.origin.fetch >/dev/null 2>&1; then :; else bad "A25 fixture: could not unset remote.origin.fetch"; fi
run_gate_cell "$WORK/a25" 20 CELL_PREFLIGHT_REPO="$WORK/a25/repo" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 3 ] && ok "A25 a checkout with NO fetch refspec is still MEASURED (exit 3 on a stale one)" \
                || bad "A25 expected exit 3, got $RC: $OUT"
assert_has "A25 ...the explicit destination refreshed origin/main, so the distance is real" "behind=3" "$OUT"
assert_not_has "A25 ...never publishes the stale ref's 0 as a measurement" "behind=0" "$OUT"

# ── A26–A27: THE TWO PROPERTIES THE SUITE ITSELF LACKED ─────────────────────────────────────────

# A26 — THE SUITE MUST NOT MEASURE THE CHECKOUT IT WAS STARTED IN. This is the CI red, made
# executable: a fixture clone 60 commits behind (> the 50 default), the SUITE's cwd moved into it, and
# a capability probe that reaches the staleness read with NOTHING named. Pre-fix this arm inherits that
# cwd and reads `repo=repo behind=60` → refused; post-fix the probe runs from `$NEUTRAL` and answers
# `ok`. ⛔ `git` IS SHIMMED TO ALWAYS FAIL so the arm cannot fetch anything on ANY host, including a
# cell whose live `/tmp/cell-ai` the default candidate list would otherwise reach — the resolved
# checkout is still visible as `repo=<name>` on the line, which is what this arm asserts on, so the
# shim costs the assertion nothing and buys hermeticity everywhere.
mk_repo "$WORK/a26" 60 || bad "A26 fixture: could not build a git repo"
mkdir -p "$WORK/a26/shim" "$WORK/a26/home"
printf '#!/bin/sh\nexit 1\n' >"$WORK/a26/shim/git"; chmod +x "$WORK/a26/shim/git"
make_stub "$WORK/a26" answer; make_keys "$WORK/a26"
a26_here="$PWD"
cd "$WORK/a26/repo" || bad "A26 fixture: could not enter the stale checkout"
from_neutral env -u DEEPSEEK_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u CELL_PREFLIGHT_REPO -u CELL_PREFLIGHT_MAX_BEHIND -u CELL_PREFLIGHT_FETCH_BOUND \
  PATH="$WORK/a26/bin:$WORK/a26/shim:$PATH" HOME="$WORK/a26/home" \
  bash "$TARGET" --keys "$WORK/a26/keys.env" --quiet --bound 20
a26_rc="$RC"; a26_out="$OUT"
cd "$a26_here" || bad "A26 could not restore the suite's cwd"
[ "$a26_rc" -eq 0 ] && ok "A26 a >MAX_BEHIND caller cwd does not refuse a capability arm (exit 0)" \
                 || bad "A26 expected exit 0 with the suite started inside a stale checkout, got $a26_rc: $a26_out"
assert_not_has "A26 ...because the probe did NOT measure the checkout the SUITE was started in" "repo=repo" "$a26_out"
assert_not_has "A26 ...so the suite can never red on the box (or worktree) it runs on" "why=stale-code" "$a26_out"

# A27 — THE BOUNDARY. The documented semantics are "refuse when MORE than CELL_PREFLIGHT_MAX_BEHIND",
# so `behind == MAX_BEHIND` is READY. A17 pins a refusal with slack and A17b an acceptance with slack;
# neither covers the boundary, and `-gt` → `-ge` left the suite green (review of 92ec5cd67, P2-1) — so
# an edit to that one comparison could change the verdict at the exact point the knob is set to.
mk_repo "$WORK/a27" 3 || bad "A27 fixture: could not build a git repo"
make_stub "$WORK/a27" answer; make_keys "$WORK/a27"
run_gate_cell "$WORK/a27" 20 CELL_PREFLIGHT_REPO="$WORK/a27/repo" CELL_PREFLIGHT_MAX_BEHIND=3
[ "$RC" -eq 0 ] && ok "A27 behind == MAX_BEHIND is READY (the bound is 'more than', not 'at least')" \
                || bad "A27 expected exit 0 at behind=3 max_behind=3, got $RC: $OUT"
assert_has "A27 ...and reports the boundary it accepted" "behind=3" "$OUT"
assert_not_has "A27 ...and never refuses at the boundary itself" "why=stale-code" "$OUT"

# ── A28–A32: WHICH ROLE THE READING IS ABOUT, AND A FETCH THAT LOSES A RACE ──────────────────────
# The three findings below are the review of `38f24c074`. They share one shape: the reading was
# truthful, and the VERDICT drawn from it was wrong for the tree it was drawn about.

# A28 — A BRANCH IS NOT A BASE. This is the SAME distance (`behind=3`) that A17 REFUSES on, and the
# only difference is what the tree IS: on a base the count is the distance from main; on a branch it is
# mostly main's own unmerged commits, and for a fixer integrating them IS the assigned work. Refusing it
# is deterministic and non-transient, and the only work that would clear it is the work the refusal
# blocks BEFORE the process starts — `fix-one.sh` passes `WIP_PATH="$WT"`, a worktree checked out on the
# PR branch — so the fixer population deadlocks permanently (review of 38f24c074, P1).
make_stub "$WORK/a28" answer; make_keys "$WORK/a28"
mk_repo "$WORK/a28" 3 || bad "A28 fixture: could not build a git repo"
g -C "$WORK/a28/repo" commit -q --allow-empty -m "the PR's own commit" || bad "A28 fixture: could not commit on the branch"
run_gate_cell "$WORK/a28" 20 CELL_PREFLIGHT_REPO="$WORK/a28/repo" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A28 a PR-branch worktree over the threshold is ADMITTED (exit 0), not deadlocked" \
                || bad "A28 expected exit 0, got $RC: $OUT"
assert_has "A28 ...the reading still reports the distance" "behind=3" "$OUT"
assert_has "A28 ...and names the role it measured, so the number is not read as a base's" "role=branch" "$OUT"
assert_has "A28 ...and flags the stale base without refusing the work" "stale_base=1" "$OUT"
assert_not_has "A28 ...never the permanent refusal a fixer cannot clear" "why=stale-code" "$OUT"
# A28b — `stale_base` is the THRESHOLD's reading, not a constant: under a threshold the branch satisfies
# it is absent. Without this, `stale_base=1` on every branch would pass A28 and mean nothing.
run_gate_cell "$WORK/a28" 20 CELL_PREFLIGHT_REPO="$WORK/a28/repo" CELL_PREFLIGHT_MAX_BEHIND=5
[ "$RC" -eq 0 ] && ok "A28b the same branch is READY under a threshold it satisfies (exit 0)" \
                || bad "A28b expected exit 0 at max_behind=5, got $RC: $OUT"
assert_not_has "A28b ...and carries no stale_base at all" "stale_base=1" "$OUT"

# A29 — A NAMED SUBDIRECTORY IS THAT CHECKOUT. `spawn-gate.sh` names `$WIP_PATH`/`$PWD` unconditionally,
# so pre-fix a spawn whose cwd was not the tree's ROOT reported `reason=not-a-checkout` and admitted on a
# WARN — the gate silent for every caller that was not standing at the top level (review of 38f24c074,
# P3-1). `git rev-parse --show-toplevel` answers the question the caller actually asked.
make_stub "$WORK/a29" answer; make_keys "$WORK/a29"
mk_repo "$WORK/a29" 0 || bad "A29 fixture: could not build a git repo"
mkdir -p "$WORK/a29/repo/pkg/deep" || bad "A29 fixture: could not create the subdirectory"
run_gate_cell "$WORK/a29" 20 CELL_PREFLIGHT_REPO="$WORK/a29/repo/pkg/deep" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A29 a named SUBDIRECTORY of a checkout is still measurable (exit 0)" \
                || bad "A29 expected exit 0, got $RC: $OUT"
assert_has "A29 ...resolved UP to the checkout the work is actually on" "repo=repo" "$OUT"
assert_has "A29 ...and measured, instead of degrading to an admitted WARN" "behind=0" "$OUT"
assert_not_has "A29 ...never reported as 'not a checkout' just because it is not the root" "reason=not-a-checkout" "$OUT"

# A30 — AND THE WALK-UP MUST NOT INVENT A CHECKOUT. A30 has the OPPOSITE expectation to A29 for the same
# code, which is what keeps A29 from being satisfied by "accept any path".
make_stub "$WORK/a30" answer; make_keys "$WORK/a30"
mkdir -p "$WORK/a30/loose" || bad "A30 fixture: could not create a non-checkout dir"
run_gate_cell "$WORK/a30" 20 CELL_PREFLIGHT_REPO="$WORK/a30/loose" CELL_PREFLIGHT_MAX_BEHIND=2
[ "$RC" -eq 0 ] && ok "A30 a named path in NO checkout is still admitted on an unknown reading (exit 0)" \
                || bad "A30 expected exit 0, got $RC: $OUT"
assert_has "A30 ...and is REPORTED as not-a-checkout, never guessed at" "reason=not-a-checkout" "$OUT"
assert_has "A30 ...with the reading it could not make" "behind=unknown" "$OUT"

# A31 — A FETCH THAT LOSES THE REF LOCK RACE IS MEASURABLE, NOT SILENT. Every lane on a box fetches into
# the SAME clone once per spawn, so concurrent probes CAS-race on `refs/remotes/origin/main`; MEASURED at
# 7 of 8 concurrent fetches failing in one wave with `error: cannot lock ref … is at X but expected Y`.
# Publishing that as `behind=unknown` silences the gate exactly while a wave is dispatching (review of
# 38f24c074, P3-3). The loser's read is recoverable by RE-RUNNING, so the failure is retried — twice at
# most — and the line says how many attempts it took.
REAL_GIT="$(command -v git)"
mk_fetch_shim() { # mk_fetch_shim <dir> <lock-once|never-hosts> → a `git` that fails the FETCH it is told to
  local d="$1" mode="$2"
  mkdir -p "$d" || return 1
  cat >"$d/git" <<SHIM
#!/usr/bin/env bash
case " \$* " in
  *" fetch "*)
    n=\$(cat "$d/fetches" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" >"$d/fetches"
    case "$mode" in
      lock-once)   [ "\$n" -eq 1 ] && { echo "error: cannot lock ref 'refs/remotes/origin/main': is at 1111111 but expected 2222222" >&2; exit 1; } ;;
      never-hosts) echo "fatal: unable to access 'https://example.invalid/x': Could not resolve host: example.invalid" >&2; exit 128 ;;
    esac ;;
esac
exec "$REAL_GIT" "\$@"
SHIM
  chmod +x "$d/git"
}
make_stub "$WORK/a31" answer; make_keys "$WORK/a31"
mk_repo "$WORK/a31" 3 || bad "A31 fixture: could not build a git repo"
mk_fetch_shim "$WORK/a31/shim" lock-once || bad "A31 fixture: could not write the fetch shim"
run_gate_cell "$WORK/a31" 20 CELL_PREFLIGHT_REPO="$WORK/a31/repo" CELL_PREFLIGHT_MAX_BEHIND=2 \
              PATH="$WORK/a31/bin:$WORK/a31/shim:$PATH"
[ "$RC" -eq 3 ] && ok "A31 a fetch that lost the ref lock race still reaches the same verdict (exit 3)" \
                || bad "A31 expected exit 3 (stale base), got $RC: $OUT"
assert_has "A31 ...because the distance was still MEASURED" "behind=3" "$OUT"
assert_has "A31 ...and the line says it took two attempts" "fetch_attempts=2" "$OUT"
assert_not_has "A31 ...never the 'unknown' that admits during a dispatch wave" "behind=unknown" "$OUT"

# A32 — AND THE RETRY IS SCOPED. A dead network is NOT a lock race: it must not spend two more
# `CELL_PREFLIGHT_FETCH_BOUND`s of the spawn path's wall clock, so it reports ONE attempt.
make_stub "$WORK/a32" answer; make_keys "$WORK/a32"
mk_repo "$WORK/a32" 3 || bad "A32 fixture: could not build a git repo"
mk_fetch_shim "$WORK/a32/shim" never-hosts || bad "A32 fixture: could not write the fetch shim"
run_gate_cell "$WORK/a32" 20 CELL_PREFLIGHT_REPO="$WORK/a32/repo" CELL_PREFLIGHT_MAX_BEHIND=2 \
              PATH="$WORK/a32/bin:$WORK/a32/shim:$PATH"
[ "$RC" -eq 0 ] && ok "A32 an unanswerable network read is still a WARN, not a refusal (exit 0)" \
                || bad "A32 expected exit 0, got $RC: $OUT"
assert_has "A32 ...reported as unmeasured" "behind=unknown" "$OUT"
assert_has "A32 ...after exactly ONE attempt (the retry is scoped to the lock race)" "fetch_attempts=1" "$OUT"

# ── A33–A37: #2833 Track 2 unanimous deterministic box-network refusal & degraded WARN ──────────
mk_net_stub() {
  local d="$1" body="$2"
  mkdir -p "$d/bin"
  cat > "$d/bin/pi" <<EOF
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "pi 1.0.0"; exit 0; }
$body
EOF
  chmod +x "$d/bin/pi"
}

# A33 — unanimous DNS ENOTFOUND across all attempts -> why=box-network net_class=dns net_code=ENOTFOUND
mk_net_stub "$WORK/a33" '
echo "[http-pool-hygiene] installed"
echo "[http-pool-hygiene] transport-error class=dns code=ENOTFOUND host=api.deepseek.com (not retried)"
echo "[http-pool-hygiene] summary status=installed intercepted=1 rotations=0 dns_errors=1 tls_errors=0 last_net_err=dns:ENOTFOUND recovered=0"
exit 1'
make_keys "$WORK/a33"
run_gate_cell "$WORK/a33" 10 PATH="$WORK/a33/bin:$PATH"
[ "$RC" -eq 3 ] && ok "A33 unanimous DNS ENOTFOUND refuses with exit 3" || bad "A33 expected exit 3, got $RC: $OUT"
assert_has "A33 emits why=box-network" "why=box-network" "$OUT"
assert_has "A33 names net_class=dns" "net_class=dns" "$OUT"
assert_has "A33 names net_code=ENOTFOUND" "net_code=ENOTFOUND" "$OUT"

# A34 — unanimous TLS failure even when killed at bound (A_KILLED=1 skips exit footer!) -> why=box-network
mk_net_stub "$WORK/a34" '
echo "[http-pool-hygiene] transport-error class=tls code=DEPTH_ZERO_SELF_SIGNED_CERT host=api.deepseek.com (not retried)"
sleep 10'
make_keys "$WORK/a34"
run_gate_cell "$WORK/a34" 1 PATH="$WORK/a34/bin:$PATH"
[ "$RC" -eq 3 ] && ok "A34 unanimous TLS on killed attempt (A_KILLED=1) refuses with exit 3" || bad "A34 expected exit 3, got $RC: $OUT"
assert_has "A34 emits why=box-network even without exit summary" "why=box-network" "$OUT"
assert_has "A34 names net_class=tls" "net_class=tls" "$OUT"

# A35 — NON-unanimous (attempt 1 DNS, attempt 2 plain fast exit without DNS) -> stays why=no-answer
mk_net_stub "$WORK/a35" '
cntf="'"$WORK/a35"'/cnt"
n=$(cat "$cntf" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" >"$cntf"
if [ "$n" -eq 1 ]; then
  echo "[http-pool-hygiene] transport-error class=dns code=ENOTFOUND host=api.deepseek.com (not retried)"
fi
exit 1'
make_keys "$WORK/a35"
run_gate_cell "$WORK/a35" 10 PATH="$WORK/a35/bin:$PATH"
[ "$RC" -eq 3 ] && ok "A35 non-unanimous attempt mix exits 3" || bad "A35 expected exit 3, got $RC: $OUT"
assert_has "A35 falls through to why=no-answer (never box-network unless unanimous)" "why=no-answer" "$OUT"
assert_not_has "A35 does NOT emit why=box-network" "why=box-network" "$OUT"

# A36 — transient EAI_AGAIN on attempt 1 + backoff + recovery on attempt 2 -> ok (exit 0)
mk_net_stub "$WORK/a36" '
cntf="'"$WORK/a36"'/cnt"
n=$(cat "$cntf" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" >"$cntf"
if [ "$n" -eq 1 ]; then
  echo "[http-pool-hygiene] transport-error class=dns code=EAI_AGAIN host=api.deepseek.com (not retried)"
  exit 1
fi
echo "PF_OK_4f2c"
exit 0'
make_keys "$WORK/a36"
run_gate_cell "$WORK/a36" 10 CELL_PREFLIGHT_EAI_AGAIN_BACKOFF_S=1 PATH="$WORK/a36/bin:$PATH"
[ "$RC" -eq 0 ] && ok "A36 transient EAI_AGAIN recovers on attempt 2 -> exit 0" || bad "A36 expected exit 0, got $RC: $OUT"
assert_has "A36 emits LANE_CAPABILITY=ok" "LANE_CAPABILITY=ok" "$OUT"

# A37 — why=no-answer with http-pool-hygiene absent emits degraded WARN on stderr
mk_net_stub "$WORK/a37" 'echo "silent fail"; exit 1'
make_keys "$WORK/a37"
A37_ERR="$(CELL_HOME="$WORK/a37" HOME="$WORK/a37" PATH="$WORK/a37/bin:$PATH" \
  bash "$TARGET" --keys "$WORK/a37/keys.env" --bound 10 --attempts 2 2>&1 >/dev/null || true)"
assert_has "A37 emits degraded WARN on stderr when hygiene absent" "WARN why=no-answer with http-pool-hygiene=absent" "$A37_ERR"

# A38 — make_stub uses a quoted heredoc so literal backticks are inert (#4812)
T_stub="$WORK/a38-heredoc"; mkdir -p "$T_stub/bin" "$T_stub/canary_bin"
cat >"$T_stub/canary_bin/pi" <<'CANARY'
#!/usr/bin/env bash
printf 'hit\n' >> "${CANARY_HIT:?}"
echo "canary executed" >&2
exit 99
CANARY
chmod +x "$T_stub/canary_bin/pi"
printf 'if then\n' >"$T_stub/bad.stdin"
( export CANARY_HIT="$T_stub/canary.hit"; PATH="$T_stub/canary_bin:$PATH"; make_stub "$T_stub" "answer" ) <"$T_stub/bad.stdin" 2>"$T_stub/gen.err"
[ ! -s "$T_stub/gen.err" ] && ok "A38 make_stub emitted zero stderr under poisoned PATH" || bad "A38 make_stub emitted stderr: $(cat "$T_stub/gen.err")"
[ ! -e "$T_stub/canary.hit" ] && ok "A38 make_stub never executed PATH pi canary" || bad "A38 make_stub executed PATH pi canary"
bash -n "$T_stub/bin/pi" 2>/dev/null && ok "A38 generated pi stub passes bash -n" || bad "A38 generated pi stub failed bash -n"
grep -Fq '`pi`' "$T_stub/bin/pi" && ok "A38 generated pi stub preserves literal \`pi\`" || bad "A38 generated pi stub lost literal \`pi\`"
[ "$(_clp_shq "a'b")" = "'a'\''b'" ] && ok "A38 _clp_shq escapes single quotes cleanly" || bad "A38 _clp_shq failed: $(_clp_shq "a'b")"

# A39 — --provider codex supports codex login status, refuses keys-unreadable and codex-missing
A39="$WORK/a39-codex"; mkdir -p "$A39/bin" "$A39/empty-bin"
unset CODEX_RATE_LIMIT_LATCH_PATH LANE_PREFLIGHT_SKIP_CODEX_QUOTA
cat > "$A39/bin/codex" <<'FCXPF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "codex-cli 0.180.0"; exit 0; fi
if [ "${1:-}" = "login" ] && [ "${2:-}" = "status" ]; then
  if [ "${CX_STORED_KEY:-}" = 1 ]; then echo 'API key configured - fixture' >&2; exit 0; fi
  [ "${CX_PF_AUTH:-0}" = "1" ] && exit 0 || exit 1
fi
if [ "${1:-}" = app-server ] && [ -n "${CX_PCT:-}" ]; then
  touch "$HOME/rpc"
  read -r init
  echo '{"id":1,"result":{}}'
  read -r initialized
  read -r limits
  printf '{"id":2,"result":{"rateLimits":{"planType":"pro","primary":{"usedPercent":%s,"resetsAt":4102444800}}}}\n' "$CX_PCT"
  exit 0
fi
if [ "${1:-}" = "exec" ]; then
  printf '%s\n' "$@" > "${CX_PF_ARGV:?}"
  echo "PF_OK_4f2c"
  exit 0
fi
exit 1
FCXPF
chmod +x "$A39/bin/codex"
A39_OUT="$(cd "$A39" && env -u CODEX_API_KEY -u PI_LANE_MODEL CELL_HOME="$A39" HOME="$A39" \
  CODEX_BIN="$A39/bin/codex" CX_PF_AUTH=1 CX_PF_ARGV="$A39/argv" PATH="$A39/bin:/usr/bin:/bin" \
  bash "$TARGET" --provider codex --bound 10 --attempts 1 2>/dev/null)"; A39_RC=$?
[ "$A39_RC" -eq 0 ] && ok "A39a --provider codex passes via codex login status rc=0" || bad "A39a expected 0, got $A39_RC: $A39_OUT"
assert_has "A39b emits model=codex/gpt-6.2-sol and key=codex-login" "model=codex/gpt-6.2-sol" "$A39_OUT"
assert_has "A39c emits key=codex-login" "key=codex-login" "$A39_OUT"
grep -qF 'read-only' "$A39/argv" && grep -qF 'gpt-6.2-sol' "$A39/argv" \
  && ok "A39d codex exec token probe uses --sandbox read-only and default gpt-6.2-sol" \
  || bad "A39d unexpected codex exec argv: $(cat "$A39/argv" 2>/dev/null)"

A39B_OUT="$(cd "$A39" && env -u CODEX_API_KEY CELL_HOME="$A39" HOME="$A39" \
  CODEX_BIN="$A39/bin/codex" CX_PF_AUTH=0 CX_PF_ARGV="$A39/argv2" PATH="$A39/bin:/usr/bin:/bin" \
  bash "$TARGET" --provider codex --bound 10 --attempts 1 2>/dev/null)"; A39B_RC=$?
[ "$A39B_RC" -eq 2 ] && ok "A39e logged-out codex refuses rc=2" || bad "A39e expected 2, got $A39B_RC: $A39B_OUT"
assert_has "A39f logged-out codex emits why=keys-unreadable" "why=keys-unreadable" "$A39B_OUT"

A39C_OUT="$(cd "$A39" && env -u CODEX_API_KEY CELL_HOME="$A39" HOME="$A39" \
  CODEX_BIN="" PATH="/usr/bin:/bin" \
  bash "$TARGET" --provider codex --bound 10 --attempts 1 2>/dev/null)"; A39C_RC=$?
[ "$A39C_RC" -eq 2 ] && ok "A39g missing codex refuses rc=2" || bad "A39g expected 2, got $A39C_RC: $A39C_OUT"
assert_has "A39h missing codex emits why=codex-missing" "why=codex-missing" "$A39C_OUT"

quota_preflight() {
  rm -f "$A39/exec" "$A39/rpc"
  (cd "$A39" && env -u CODEX_API_KEY CELL_HOME="$A39" HOME="$A39" \
    CODEX_BIN="$A39/bin/codex" CX_PF_AUTH=1 CX_PF_ARGV="$A39/exec" PATH="$A39/bin:/usr/bin:/bin" \
    "$@" bash "$TARGET" --provider codex --bound 10 --attempts 1)
}
quota_out="$(quota_preflight CX_PCT=101)"; quota_rc=$?
[ "$quota_rc" -eq 3 ] && [ -f "$A39/rpc" ] && [ ! -e "$A39/exec" ] \
  && ok "A39 exhausted OAuth avoids exec" || bad "A39 exhausted rc=$quota_rc: $quota_out"
assert_has "A39 quota evidence" "LANE_CAPABILITY=refused why=codex-rate-limited used_pct=101 resets_at=4102444800 plan=pro" "$quota_out"
cell_scripts="$A39/cell/.pi/agent/scripts"
mkdir -p "$cell_scripts/fleet" "$A39/login"
cp "$TARGET" "$cell_scripts/"
cp "$HERE/../../tools/fleet/codex_rate_limit.py" "$cell_scripts/fleet/"
split_out="$(TARGET="$cell_scripts/cell-lane-preflight.sh" quota_preflight \
  CELL_HOME="$A39/cell" HOME="$A39/login" CX_PCT=100)"; split_rc=$?
[ "$split_rc" -eq 3 ] && [[ "$split_out" == *why=codex-rate-limited* ]] && [ ! -e "$A39/exec" ] \
  && [ -s "$A39/login/.pi/agent/state/codex-rate-limit-latch.json" ] \
  && ok "A39 split-home helper refuses before exec" || bad "A39 split-home rc=$split_rc: $split_out"
for mode in CX_PCT=broken CX_PCT=42; do
  quota_preflight "$mode" >/dev/null && [ -f "$A39/rpc" ] && [ -s "$A39/exec" ] \
    && ok "A39 $mode still executes" || bad "A39 $mode blocked execution"
done
for mode in LANE_PREFLIGHT_SKIP_CODEX_QUOTA=1 CODEX_API_KEY=test CX_STORED_KEY=1; do
  quota_preflight CX_PCT=100 "$mode" >/dev/null && [ ! -e "$A39/rpc" ] && [ -s "$A39/exec" ] \
    && ok "A39 $mode skips OAuth quota" || bad "A39 $mode did not bypass quota"
done

# A40 — $HOME/pi-keys.env fallback (credential + standalone PI_LANE_*) and ENV_FILE=/dev/null isolation
A40="$WORK/a40-pikeys"; mkdir -p "$A40/home" "$A40/bin"
cat > "$A40/bin/pi" <<'FPI40'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "1.2.0"; exit 0; fi
[ -n "${VENICE_API_KEY:-}" ] && echo "PF_OK_4f2c" && exit 0
echo "missing VENICE_API_KEY" >&2; exit 1
FPI40
chmod +x "$A40/bin/pi"
cat > "$A40/bin/codex" <<'FCX40'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "codex-cli 0.180.0"; exit 0; fi
if [ "${1:-}" = "login" ] && [ "${2:-}" = "status" ]; then exit 0; fi
if [ "${1:-}" = "exec" ]; then echo "PF_OK_4f2c"; exit 0; fi
exit 1
FCX40
chmod +x "$A40/bin/codex"
mk_repo "$A40/repo" 0 || bad "A40 fixture: could not build a git repo"
printf 'export VENICE_API_KEY=sk-venice-a40\n' > "$A40/home/pi-keys.env"
chmod 600 "$A40/home/pi-keys.env"

A40A_OUT="$(cd "$A40" && env -u VENICE_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$A40/home" PATH="$A40/bin:/usr/bin:/bin" \
  bash "$TARGET" --provider venice --repo "$A40/repo" --bound 10 --attempts 1 2>/dev/null)"; A40A_RC=$?
[ "$A40A_RC" -eq 0 ] && ok "A40a reads non-codex credential from \$HOME/pi-keys.env without --keys" || bad "A40a expected 0, got $A40A_RC: $A40A_OUT"
assert_has "A40b emits key=.../pi-keys.env" "pi-keys.env" "$A40A_OUT"

printf 'export PI_LANE_PROVIDER=codex\nexport PI_LANE_MODEL=gpt-6.2-sol\n' >> "$A40/home/pi-keys.env"
A40B_OUT="$(cd "$A40" && env -u CODEX_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$A40/home" CODEX_BIN="$A40/bin/codex" \
  PATH="$A40/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A40/repo" --bound 10 --attempts 1 2>/dev/null)"; A40B_RC=$?
[ "$A40B_RC" -eq 0 ] && ok "A40c standalone preflight resolves PI_LANE_PROVIDER/MODEL from \$HOME/pi-keys.env" || bad "A40c expected 0, got $A40B_RC: $A40B_OUT"
assert_has "A40d resolves codex/gpt-6.2-sol" "model=codex/gpt-6.2-sol" "$A40B_OUT"

A40C_OUT="$(cd "$A40" && env -u VENICE_API_KEY -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL ENV_FILE=/dev/null HOME="$A40/home" \
  PATH="$A40/bin:/usr/bin:/bin" \
  bash "$TARGET" --provider venice --repo "$A40/repo" --bound 10 --attempts 1 2>/dev/null)"; A40C_RC=$?
[ "$A40C_RC" -eq 2 ] && ok "A40e ENV_FILE=/dev/null blocks \$HOME/pi-keys.env leakage" || bad "A40e expected 2, got $A40C_RC: $A40C_OUT"
assert_has "A40f emits why=keys-unreadable under ENV_FILE=/dev/null" "why=keys-unreadable" "$A40C_OUT"

# A41 — last-non-empty-wins parity (pi-keys > keys, CELL_HOME > HOME), half-pin clear, ambient provider+file model, --model alone, digit provider
A41="$WORK/a41-parity"; mkdir -p "$A41/home" "$A41/cell" "$A41/bin"
cat > "$A41/bin/pi" <<'FPI41'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "1.2.0"; exit 0; fi
echo "KEY=${DEEPSEEK_API_KEY:-<unset>}" > "${A41_KEY_OUT:?}"
[ -n "${DEEPSEEK_API_KEY:-}" ] && echo "PF_OK_4f2c" && exit 0
echo "missing DEEPSEEK_API_KEY" >&2; exit 1
FPI41
chmod +x "$A41/bin/pi"
cat > "$A41/bin/codex" <<'FCX41'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "codex-cli 0.180.0"; exit 0; fi
if [ "${1:-}" = "login" ] && [ "${2:-}" = "status" ]; then exit 0; fi
if [ "${1:-}" = "exec" ]; then echo "PF_OK_4f2c"; exit 0; fi
exit 1
FCX41
chmod +x "$A41/bin/codex"
mk_repo "$A41/repo" 0 || bad "A41 fixture: could not build a git repo"
printf 'export PI_LANE_MODEL=deepseek-reasoner\nexport DEEPSEEK_API_KEY=sk-from-keys\n' > "$A41/home/keys.env"
printf 'export DEEPSEEK_API_KEY=sk-from-pikeys\n' > "$A41/home/pi-keys.env"
A41A_OUT="$(cd "$A41" && env -u DEEPSEEK_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_MODEL PI_LANE_PROVIDER=deepseek A41_KEY_OUT="$A41/a.key" HOME="$A41/home" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41A_RC=$?
[ "$A41A_RC" -eq 0 ] && grep -qxF 'KEY=sk-from-pikeys' "$A41/a.key" \
  && ok "A41a last-non-empty wins: pi-keys.env key overrides keys.env" \
  || bad "A41a expected sk-from-pikeys (rc=$A41A_RC out=$A41A_OUT key=$(cat "$A41/a.key" 2>/dev/null))"
assert_has "A41b ambient PI_LANE_PROVIDER still resolves PI_LANE_MODEL from env file" "model=deepseek/deepseek-reasoner" "$A41A_OUT"

printf 'export DEEPSEEK_API_KEY=sk-from-cell\nexport PI_LANE_MODEL=deepseek-cell\n' > "$A41/cell/keys.env"
A41B_OUT="$(cd "$A41" && env -u DEEPSEEK_API_KEY -u ENV_FILE -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL A41_KEY_OUT="$A41/b.key" HOME="$A41/home" CELL_HOME="$A41/cell" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41B_RC=$?
[ "$A41B_RC" -eq 0 ] && grep -qxF 'KEY=sk-from-cell' "$A41/b.key" \
  && ok "A41c CELL_HOME/keys.env overrides HOME/* for key lookup" \
  || bad "A41c expected sk-from-cell (rc=$A41B_RC out=$A41B_OUT key=$(cat "$A41/b.key" 2>/dev/null))"
assert_has "A41d CELL_HOME/keys.env overrides HOME/* for model" "model=deepseek/deepseek-cell" "$A41B_OUT"

printf 'export PI_LANE_PROVIDER=codex\n' > "$A41/home/pi-keys.env"
A41C_OUT="$(cd "$A41" && env -u CODEX_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$A41/home" CODEX_BIN="$A41/bin/codex" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41C_RC=$?
[ "$A41C_RC" -eq 0 ] && ok "A41e file1 model-only + file2 provider-only exits 0" || bad "A41e expected 0, got $A41C_RC: $A41C_OUT"
assert_has "A41f clears bare file1 model so codex uses default gpt-6.2-sol" "model=codex/gpt-6.2-sol" "$A41C_OUT"

A41D_OUT="$(cd "$A41" && env -u DEEPSEEK_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL A41_KEY_OUT="$A41/d.key" HOME="$A41/home" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --model deepseek-flash --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41D_RC=$?
[ "$A41D_RC" -eq 0 ] && assert_has "A41g --model without --provider does not flip provider from env file" "model=deepseek/deepseek-flash" "$A41D_OUT" \
  || bad "A41g expected rc=0 and model=deepseek/deepseek-flash, got rc=$A41D_RC: $A41D_OUT"

A41E_OUT="$(cd "$A41" && env -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$A41/home" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --provider 9router --model m1 --repo "$A41/repo" --bound 10 --attempts 1 2>&1)"; A41E_RC=$?
if [ "$A41E_RC" -eq 2 ] && grep -qF 'why=keys-unreadable' <<<"$A41E_OUT" && ! grep -qi 'bad substitution' <<<"$A41E_OUT"; then
  ok "A41h digit-leading provider refuses cleanly without bad substitution"
else
  bad "A41h expected rc=2 keys-unreadable with no bad substitution, got rc=$A41E_RC: $A41E_OUT"
fi

mkdir -p "$A41/slash"
printf 'export DEEPSEEK_API_KEY=sk-slash-keys\n' > "$A41/slash/keys.env"
printf 'export DEEPSEEK_API_KEY=sk-slash-pikeys\n' > "$A41/slash/pi-keys.env"
A41F_OUT="$(cd "$A41" && env -u DEEPSEEK_API_KEY -u ENV_FILE -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL A41_KEY_OUT="$A41/f.key" HOME="$A41/slash/" CELL_HOME="$A41/slash" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41F_RC=$?
[ "$A41F_RC" -eq 0 ] && grep -qxF 'KEY=sk-slash-pikeys' "$A41/f.key" \
  && ok "A41i trailing-slash HOME equals CELL_HOME so pi-keys.env wins over keys.env" \
  || bad "A41i expected rc=0 sk-slash-pikeys (rc=$A41F_RC out=$A41F_OUT key=$(cat "$A41/f.key" 2>/dev/null))"

A41J_OUT="$(cd "$A41" && env -u DEEPSEEK_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER PI_LANE_MODEL=deepseek-flash A41_KEY_OUT="$A41/j.key" HOME="$A41/home" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41J_RC=$?
[ "$A41J_RC" -eq 0 ] && assert_has "A41j ambient PI_LANE_MODEL does not pair with env-file PI_LANE_PROVIDER=codex" "model=deepseek/deepseek-flash" "$A41J_OUT" \
  || bad "A41j expected rc=0 and model=deepseek/deepseek-flash, got rc=$A41J_RC: $A41J_OUT"

mkdir -p "$A41/ws-switch"
printf 'export PI_LANE_PROVIDER=deepseek\nexport PI_LANE_MODEL=deepseek-reasoner\n' > "$A41/ws-switch/keys.env"
printf 'export PI_LANE_PROVIDER=codex\nexport PI_LANE_MODEL="bad model"\n' > "$A41/ws-switch/pi-keys.env"
A41K_OUT="$(cd "$A41" && env -u CODEX_API_KEY -u ENV_FILE -u CELL_HOME -u LANE_PREFLIGHT_KEYS \
  -u PI_LANE_PROVIDER -u PI_LANE_MODEL HOME="$A41/ws-switch" CODEX_BIN="$A41/bin/codex" PATH="$A41/bin:/usr/bin:/bin" \
  bash "$TARGET" --repo "$A41/repo" --bound 10 --attempts 1 2>/dev/null)"; A41K_RC=$?
[ "$A41K_RC" -eq 0 ] && assert_has "A41k provider switch with whitespace PI_LANE_MODEL clears prior model" "model=codex/gpt-6.2-sol" "$A41K_OUT" \
  || bad "A41k expected rc=0 and model=codex/gpt-6.2-sol, got rc=$A41K_RC: $A41K_OUT"

printf '\ncell-lane-preflight: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
