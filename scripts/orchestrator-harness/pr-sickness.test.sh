#!/bin/bash
# pr-sickness.test.sh — THE PR SICKNESS QUEUE, driven against stub `gh` / stub spawn.
#
# ⛔ WHAT THIS SUITE IS FOR. Nothing in the fleet re-visited a red PR: the acting-case arms only
# handle a red check that is in the repo's REQUIRED set, and the red-fixer role only runs after a
# RAIL refusal. Measured 2026-10-22: seven lanes landed nothing and 25 tortoise PRs sat `blocked`.
# The defect is not a log sentence, so nothing here greps prose for a claim: every assertion is on
# (a) the work item ACTUALLY emitted, (b) the spawn ACTUALLY recorded, and (c) the brief's CONTENT.
#
# ⛔ NON-VACUITY IS MEASURED, NOT ASSERTED IN PROSE. Each behaviour below has a targeted MUTATION of
# the shipped module applied to a copy, and the suite requires the matching check to go RED on the
# mutant (section (f), and the per-test mutation lines). A test that passes on a module with its own
# arm deleted proves nothing; that is what the `mut-*` runs are for.
#
# Hermetic: no network, no tmux, no real gh. Run: bash pr-sickness.test.sh
# PS_HERE lets a copy of this suite run from outside the checkout (used when bisecting the
# checkout guard, which scans THIS file's discards); the shipped invocation needs no env.
HERE="${PS_HERE:-$(cd "$(dirname "$0")" && pwd)}"
MOD="$HERE/pr-sickness.sh"
[ -f "$MOD" ] || { echo "FATAL: $MOD not found"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export TMP FIX STATE FLAGS
OR="example/repo"
FIX="$TMP/fix"; STATE="$TMP/state"; FLAGS="$TMP/flags"
mkdir -p "$FIX" "$STATE" "$FLAGS" "$TMP/bin"
PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
eq()  { [ "$1" = "$2" ] && ok "$3" || bad "$3 (got '$1', want '$2')"; }
has() { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3 (missing '$2')"; }
no()  { grep -qF -- "$2" <<<"$1" && bad "$3 (FOUND '$2')" || ok "$3"; }

# mut <name> <exact-old> <exact-new> -> prints the mutant path. Declared beside the assertion helpers
# because SEVERAL sections use it (the review-rejection arm needs its own mutants inline).
mut() { # <name> <exact-old> <exact-new> -> prints the mutant path
  python3 - "$MOD" "$TMP/mut-$1.sh" "$2" "$3" <<'PY'
import sys
src = open(sys.argv[1]).read(); old = sys.argv[3]; new = sys.argv[4]
assert old in src, "mutation target not found: " + old
open(sys.argv[2], "w").write(src.replace(old, new, 1))
PY
  printf '%s' "$TMP/mut-$1.sh"
}

# ── the fake `gh`: one binary, both surfaces (api + run view) ────────────────────────────────────
cat > "$TMP/bin/gh" <<'GH'
#!/bin/bash
F="${PS_FIX:?}"
case "${1:-}" in
  api)
    # ⛔ EVERY PATH THIS STUB IS ASKED FOR IS RECORDED (#2927). The repair pass must not read the CI
    # queue at all, and "no skip line was printed" is not evidence of that — a gate that reads and then
    # ignores the answer looks identical in the output. This file is the measurement.
    printf '%s\n' "$*" >> "$F/gh-calls" 2>/dev/null
    shift
    # ── agent-infra#4011: the review-rejection arm ESCALATES on the PR. Both halves are answered here
    # so the arm can be driven hermetically: the idempotence read (GET …/issues/<n>/comments) and the
    # post (POST …/issues/<n>/comments). A POST is recorded to a file the suite counts.
    method=GET
    if [ "${1:-}" = "-X" ]; then method="${2:-GET}"; shift 2; fi
    [ "${1:-}" = "--paginate" ] && shift
    [ "${1:-}" = "--allow-escape-sequences" ] && shift
    ep="${1:-}"
    if [ "$method" = "POST" ]; then
      # `fail-post` makes the POST FAIL, which is how the suite proves the escalation's ORDER: a head
      # must not be parked on a failed post, or `ps_gates` refuses it and the comment is lost for ever.
      [ -f "$F/fail-post" ] && { echo "gh: HTTP 502 from the API" >&2; exit 1; }
      case "$ep" in
        *"/issues/"*)
          body=""
          while [ $# -gt 0 ]; do
            case "$1" in -f) body="${2:-}"; shift 2 ;; *) shift ;; esac
          done
          printf '%s\n' "${body#body=}" >> "$F/comment-posts.log" 2>/dev/null
          exit 0 ;;
        *) exit 1 ;;
      esac
    fi
    case "$ep" in
      *"/issues/"*)
        n="$(printf '%s' "$ep" | sed -n 's#.*/issues/\([0-9][0-9]*\)/.*#\1#p')"
        cat "$F/comments-$n.json" 2>/dev/null || printf '[]\n'
        exit 0 ;;
    esac
    case "$ep" in
      *"/pulls?state=open"*)
        [ -f "$F/fail-listing" ] && { echo "gh: HTTP 502 from the API" >&2; exit 1; }
        cat "$F/pulls.json" 2>/dev/null || exit 1
        exit 0 ;;
      *"/check-runs"*)
        sha="$(printf '%s' "$ep" | sed -n 's#.*/commits/\([0-9a-f]*\)/check-runs.*#\1#p')"
        [ -f "$F/fail-surface-$sha" ] && exit 1                 # non-zero + EMPTY body
        [ -f "$F/surface-$sha.json" ] && { cat "$F/surface-$sha.json"; exit 0; }
        exit 1 ;;
      *"/actions/jobs/"*)
        case "$ep" in */logs) ;; *) exit 1 ;; esac
        jid="$(printf '%s' "$ep" | sed -n 's#.*/actions/jobs/\([0-9][0-9]*\)/logs.*#\1#p')"
        [ -f "$FIX/joblog-$jid.txt" ] && { cat "$FIX/joblog-$jid.txt"; exit 0; }
        exit 1 ;;
      *"/actions/runs?status=in_progress"*)
        # Answered for the arm that drives the SHIPPED `ci-queue.sh` (#2927): a queue whose in-progress
        # count is unanswerable reads as an unreadable queue, which would make that arm pass for the
        # wrong reason.
        printf '{"total_count": %s, "workflow_runs": []}\n' "$(cat "$F/running" 2>/dev/null || echo 0)"
        exit 0 ;;
      *"/actions/runs?status=queued"*)
        if [ -f "$F/queued-seq" ]; then
          n="$(head -1 "$F/queued-seq" 2>/dev/null)"
          tail -n +2 "$F/queued-seq" > "$F/queued-seq.next" 2>/dev/null && mv "$F/queued-seq.next" "$F/queued-seq" 2>/dev/null
          printf '{"total_count": %s, "workflow_runs": []}\n' "${n:-0}"
          exit 0
        fi
        printf '{"total_count": %s, "workflow_runs": []}\n' "$(cat "$F/queued" 2>/dev/null || echo 0)"
        exit 0 ;;
      *"/actions/runners"*)
        n="$(cat "$F/runners" 2>/dev/null || echo 5)"
        printf '{"total_count": %s, "runners": [' "$n"
        i=1; while [ "$i" -le "$n" ]; do
          [ "$i" -gt 1 ] && printf ','
          printf '{"status":"online","busy":true}'
          i=$((i+1))
        done
        printf ']}\n'; exit 0 ;;
      *) exit 1 ;;
    esac ;;
  run)
    shift; cmd="${1:-}"; shift || true
    [ "$cmd" = "view" ] || exit 1
    jid=""; rid=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --job) jid="${2:-}"; shift 2 ;;
        --repo) shift 2 ;;
        --log|--log-failed) shift ;;
        *) rid="$1"; shift ;;
      esac
    done
    for f in "$F/log-$jid.txt" "$F/log-$rid.txt"; do [ -f "$f" ] && { cat "$f"; exit 0; }; done
    exit 1 ;;
  *) exit 1 ;;
esac
GH
chmod +x "$TMP/bin/gh"

# ── the stubs the module falls back to (no wt_*, no claim registry in a unit test) ──────────────
cat > "$TMP/stubs.sh" <<'ST'
# ⛔ THE ROUTER IS PINNED ABSENT FOR THIS SUITE (agent-infra #2866). `ps_decide` consults the PR state
# router before it spends a fixer, and that consult would otherwise resolve the REAL module from this
# checkout and reach GitHub through the suite's stub gh — a hermetic suite that silently depends on
# the box's tree. The router's own behaviour is pinned in tools/fleet/pr_state.test.py, and the
# seam's demotions in tests/pr-state-wiring/run.sh; here it must simply not run.
PR_STATE_BIN="$TMP/no-router-in-this-suite"; export PR_STATE_BIN
ps_spawn_stub() { printf '%s\n' "$1" >> "$TMP/spawns.log"; return 0; }
ps_alive_stub() { [ -f "$FLAGS/alive-$1" ]; }
ps_claim_stub() {
  [ -f "$FLAGS/claim-unreadable" ] && { printf 'the claim registry is UNREADABLE (git ls-remote exited 128) — INCOMPLETE, never CLEAN'; return 2; }
  [ -f "$FLAGS/claim-$2" ] && { printf 'a claim on PR #%s is held by boxB until 9999999999 (held-by-live)' "$2"; return 1; }
  return 0
}
ST

# ── fixtures ────────────────────────────────────────────────────────────────────────────────────
sha_red=aaaa1111; sha_wait=bbbb2222; sha_empty=cccc3333; sha_fail=dddd4444
sha_unknown=eeee5555; sha_newest=ffff6666
red_surface() { # <sha> — completed failure on docs-lint, non-red unit, in-flight-free
  # the failing JOB's own log (what the brief must quote), written per fixture so reset_all cannot eat it
  # the JOB endpoint's own stream (the PRIMARY source) and the `gh run view` FALLBACK
  printf '2026-10-22T13:42:54.30Z ##[error]Process completed with exit code 1.\n2026-10-22T13:42:54.30Z AssertionError: test_systemic_assertion failed\n2026-10-22T13:42:55.00Z Cleaning up orphan processes\n' > "$FIX/joblog-456.txt"
  printf 'Run pytest\nFAILED tests/test_x.py::test_systemic_assertion\nAssertionError: test_systemic_assertion failed\n1 failed, 40 passed\n' > "$FIX/log-456.txt"
  cat > "$FIX/surface-$1.json" <<'J'
{"total_count":2,"check_runs":[
 {"id":11,"name":"docs-lint","app":{"slug":"github-actions"},"status":"completed","conclusion":"failure",
  "details_url":"https://github.com/example/repo/actions/runs/123/job/456"},
 {"id":12,"name":"unit","app":{"slug":"github-actions"},"status":"completed","conclusion":"success",
  "details_url":"https://github.com/example/repo/actions/runs/120/job/450"}]}
J
}
wait_surface() {
  cat > "$FIX/surface-$1.json" <<'J'
{"total_count":2,"check_runs":[
 {"id":21,"name":"docs-lint","app":{"slug":"github-actions"},"status":"completed","conclusion":"success",
  "details_url":"https://github.com/example/repo/actions/runs/200/job/500"},
 {"id":22,"name":"python-ci-gate","app":{"slug":"github-actions"},"status":"in_progress","conclusion":null,
  "details_url":"https://github.com/example/repo/actions/runs/201/job/501"}]}
J
}
pulls_one() { printf '[{"number":%s,"head":{"sha":"%s","ref":"fix/sick-%s","repo":{"full_name":"%s"}},"draft":false}]\n' "$1" "$2" "$1" "$OR" > "$FIX/pulls.json"; }
# ⛔ NO GLOBBED DISCARD ANYWHERE IN THIS FILE: the checkout guard reads a script's discards
# statically and fails the whole suite closed when one carries a wildcard (#709). Every reset
# removes an EXPLICIT directory and recreates it.
# ⛔ NO GLOBBED DISCARD HERE EITHER: `$TMP/records` joined the list with agent-infra#4011 (the review
# record store is a fixture now) and it is named EXPLICITLY for the same reason as its neighbours.
reset_all() { rm -rf "$STATE" "$FIX" "$FLAGS" "$TMP/records" "$TMP/spawns.log" 2>/dev/null; mkdir -p "$STATE" "$FIX" "$FLAGS"; }

# one pass, in a subshell so module globals never leak between cases
run_pass() { # [<module>] [extra args…]  — a first arg that is a FILE is the module, anything else is a flag
  local mod="$MOD"
  if [ -f "${1:-}" ] && [ "${1#-}" = "${1:-}" ]; then mod="$1"; shift; fi
  # ⛔ EXACTLY ONE SHIFT, AND ONLY WHEN THE MODULE WAS CONSUMED. An unconditional second `shift` ate
  # the argument of whatever flag followed (measured: `--max-spawn 5` reached ps_select as a bare `5`,
  # which its `*)` arm drops), so the capacity lever the load gate and `fix_slots` headroom rest on had
  # no coverage at all.
  ( . "$mod"; . "$TMP/stubs.sh"
    # ⛔ `AGENT_INFRA_PATH` IS PART OF THE FIXTURE, NOT AN AMBIENT CONVENIENCE. Before a fixer is spent
    # the module renders the fixer contract on THIS box (`brief_gate_probe`, #4011) and refuses with a
    # named skip when nothing renders one. The probe's ladder resolves the gate from the MODULE'S OWN
    # directory first — correct for the shipped layout, but every mutation arm below sources a MUTANT
    # copy in `$TMP`, whose directory has no `brief-gate.sh`. The remaining rungs are `${O}/`, the
    # checkout via `AGENT_INFRA_PATH`, and this box's farmed `$HOME/.pi/agent/scripts/`. A developer box
    # has the farm, so (v2)/(v3)/(v4) dispatched by accident there; on CI there is no farm and no
    # `AGENT_INFRA_PATH`, so the probe answered 80, `ps` skipped by name, and the three arms reported
    # "still holds with … mutated — vacuous" (measured 2026-11-15 on the CI runtime: 163 passed, 3
    # failed, every one of them on `skip #77: brief-gate.sh --section fixer REFUSED (exit 80)`). Naming
    # the checkout here makes the arms assert the module's behaviour instead of the runner's farm.
    PS_STATE_DIR="$STATE" PS_GH="$TMP/bin/gh" PS_FIX="$FIX" PS_OR="$OR" PS_REPO_PATH="$TMP/repo" \
      AGENT_INFRA_PATH="$HERE/../.." \
      PS_RECORD_DIR="$TMP/records" PS_MAX_REVIEW="${PS_MAX_REVIEW:-}" \
      ps_select --repo "$OR" --limit 8 "$@" ) 2>&1
}
spawns() { cat "$TMP/spawns.log" 2>/dev/null | grep -c . || true; }
rows_of() { ( . "$MOD"; PS_GH="$TMP/bin/gh" PS_FIX="$FIX" ps_surface "$OR" "$1" ); }
token_of() { # <module> <sha>  (on the shipped rows)
  ( . "$1"; PS_GH="$TMP/bin/gh" PS_FIX="$FIX" ps_verdict "$OR" "$2" )
}
pol_of() { # <module> <rows file>
  ( . "$1"; ps_polarity < "$2" )
}

echo "══ (a) a RED PR with no holder ⇒ exactly ONE work item, brief from the failure"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
out="$(run_pass)"
n="$(printf '%s\n' "$out" | grep -c '^RED #77 github-actions/docs-lint -> dispatch fix-77$')"
eq "$n" "1" "exactly one dispatch decision line, in the required shape"
eq "$(spawns)" "1" "exactly one spawn recorded"
eq "$(cat "$TMP/spawns.log" 2>/dev/null)" "fix-77" "the spawned worker is fix-77 (the name every census/reaper already knows)"
brief="$STATE/sickbrief-77.md"
[ -f "$brief" ] && ok "the work item carries a brief file" || bad "no brief file at $brief"
has "$(cat "$brief" 2>/dev/null)" "failing group: github-actions/docs-lint" "the brief NAMES the failing group"
has "$(cat "$brief" 2>/dev/null)" "run: 123" "the brief carries the RUN ID"
has "$(cat "$brief" 2>/dev/null)" "AssertionError: test_systemic_assertion failed" "the brief QUOTES the failing job's log"
has "$(cat "$brief" 2>/dev/null)" "##[error]Process completed with exit code 1." "…from the JOB endpoint (the primary source), not only the run-view fallback"
eq "$(token_of "$MOD" "$sha_red" | cut -f1)" "RED" "verdict for that surface is RED"
# …and the SAME brief when the job endpoint is unavailable (run-view fallback), so a lane is never
# dispatched with an empty failure section while a perfectly good log exists on the other path
rm -f "$FIX/joblog-456.txt"
( . "$MOD"; PS_STATE_DIR="$STATE" PS_GH="$TMP/bin/gh" PS_FIX="$FIX" ps_brief "$OR" 77 "$sha_red" github-actions/docs-lint 123 456 failure x >/dev/null )
has "$(cat "$STATE/sickbrief-77.md")" "AssertionError: test_systemic_assertion failed" "the run-view FALLBACK also quotes the log (no empty failure section)"

# newest attempt per (app,name): the OLD failure must not mask the NEW success
reset_all; pulls_one 80 "$sha_newest"
cat > "$FIX/surface-$sha_newest.json" <<'J'
{"total_count":3,"check_runs":[
 {"id":5,"name":"docs-lint","app":{"slug":"github-actions"},"status":"completed","conclusion":"failure","details_url":""},
 {"id":40,"name":"docs-lint","app":{"slug":"github-actions"},"status":"completed","conclusion":"success","details_url":""},
 {"id":9,"name":"docs-lint","app":{"slug":"other-app"},"status":"completed","conclusion":"failure","details_url":""}]}
J
eq "$(token_of "$MOD" "$sha_newest" | cut -f1)" "RED" "an OLD failure on one app does not mask a NEW success (grouping is per (app,name))"
eq "$(token_of "$MOD" "$sha_newest" | cut -f2)" "other-app/docs-lint" "the RED names the (app,name) that is actually red"

echo "══ (b) the same PR red again while the first fixer is ALIVE ⇒ no second dispatch"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass >/dev/null; touch "$FLAGS/alive-fix-77"
out="$(run_pass)"
has "$out" "skip #77: held by live session fix-77" "the second pass names the holder and skips"
eq "$(spawns)" "1" "NO second spawn while the fixer is alive"
rm -f "$FLAGS/alive-fix-77"
run_pass >/dev/null
eq "$(spawns)" "2" "with the fixer gone, the SAME red head is re-dispatched (the skip was liveness, not the budget)"
out="$(run_pass)"
has "$out" "skip #77: budget exhausted" "the head-keyed attempt budget then binds (bounded, not a loop)"
eq "$(spawns)" "2" "and nothing is spawned past it"

echo "══ (c) a WAIT PR ⇒ no dispatch (in flight is not red)"
reset_all; pulls_one 78 "$sha_wait"; wait_surface "$sha_wait"
out="$(run_pass)"
eq "$(token_of "$MOD" "$sha_wait" | cut -f1)" "WAIT" "verdict is WAIT on an in-flight group"
has "$out" "skip #78: in flight" "the pass says WHY it did not dispatch"
eq "$(spawns)" "0" "nothing spawned for a WAIT PR"

echo "══ (d) an empty / failed response ⇒ no dispatch AND a named error, never a green verdict"
reset_all; pulls_one 79 "$sha_fail"; : > "$FIX/fail-surface-$sha_fail"
out="$(run_pass)"
has "$out" "check-runs API UNREADABLE" "a FAILED call is NAMED (not 'nothing red')"
has "$out" "never a green verdict" "and it says the direction it refuses to fail in"
no "$out" " -> dispatch" "nothing dispatched from a failed read"
eq "$(spawns)" "0" "no spawn"
reset_all; pulls_one 79 "$sha_empty"
printf '{"total_count":0,"check_runs":[]}\n' > "$FIX/surface-$sha_empty.json"
out="$(run_pass)"
has "$out" "check surface for $sha_empty is EMPTY" "an EMPTY surface is NAMED"
no "$out" "skip #79: green" "an empty surface is NEVER read as green"
eq "$(spawns)" "0" "no spawn for an empty surface"
# classifier level, directly
rows_of "$sha_empty" > "$TMP/rows-empty"
eq "$(pol_of "$MOD" "$TMP/rows-empty" | cut -f1)" "NOREAD" "ps_polarity on an empty row set ⇒ NOREAD"
rows_of "$sha_unknown" > "$TMP/rows-unknown" 2>/dev/null
reset_all; pulls_one 81 "$sha_unknown"
cat > "$FIX/surface-$sha_unknown.json" <<'J'
{"total_count":1,"check_runs":[
 {"id":31,"name":"future-check","app":{"slug":"x"},"status":"completed","conclusion":"some_new_state","details_url":""}]}
J
rows_of "$sha_unknown" > "$TMP/rows-unknown"
eq "$(pol_of "$MOD" "$TMP/rows-unknown" | cut -f1)" "RED" "an UNDOCUMENTED completed conclusion is RED (allow-list polarity)"
# listing failure is its own named error + non-zero pass
reset_all; : > "$FIX/fail-listing"; printf '[]\n' > "$FIX/pulls.json"
out="$(run_pass "$MOD")"; rc=$?
has "$out" "[prsick] ENUMERATION FAILED" "a failed LISTING is named"
eq "$rc" "2" "and the pass reports rc=2 (not a silent success)"

echo "══ (e) REPAIR is never deferred on CI queue depth — the MEASURED 2026-10-27 fixture (#2927)"
# ⛔ THE LIVE NUMBERS, AND BOTH ARMS USE THEM. Measured on cell 4: `queued=33 running=2`, an 8-runner
# self-hosted fleet all online and idle, 3 of `MAX_LANES=20` lanes in use, and one RED PR needing a
# fixer. The pass printed `skip #77: backpressure(q=33,r=2)` and dispatched nothing — 41 times in one
# window — because a number about GitHub-HOSTED concurrency was pricing PR-REPAIR work, which adds no
# new CI run at all. The arm below must DISPATCH; the arm after it must still DEFER for NEW-PR
# production, which is the class the gate belongs to. Same file, same feed, same numbers.
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
echo 33 > "$FIX/queued"; echo 2 > "$FIX/running"; echo 8 > "$FIX/runners"
out="$(run_pass)"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" \
  "(e1) ARMS: queued=33 running=2 fleet=8 lanes=3/20 + a repair item pending => the repair DISPATCHES"
eq "$(spawns)" "1" "(e2) exactly one spawn — the deep queue withheld nothing"
no "$out" "backpressure" "(e3) and nothing in the pass prints a queue deferral"
# ⛔ NOT A CLAIM ABOUT A STUB: the pass must not even ASK. The stub records every API path it answers,
# so "the repair pass reads no queue depth" is measured rather than inferred from a missing skip line.
no "$(cat "$FIX/gh-calls" 2>/dev/null)" "status=queued" "(e4) the repair pass never reads the CI queue (no queued endpoint was asked)"
no "$(cat "$FIX/gh-calls" 2>/dev/null)" "actions/runners" "(e4b) …and never asks for the runner fleet either"

# ⛔ THE OTHER ARM, ON THE REAL MODULE WITH THE SAME FEED. Only NEW-PR production (and merges) add a CI
# run, so only they are queue-gated. This drives the SHIPPED `ci-queue.sh` — sourced from this
# checkout, not re-implemented — against the same stub `gh`, so the two arms cannot drift apart.
ciq_run() { # -> "<token> rc=<n>" from the shipped module, over the suite's own stub feed
  ( . "$HERE/ci-queue.sh"
    PS_FIX="$FIX"; CIQ_GH="$TMP/bin/gh"; CIQ_STATE_DIR="$TMP/ciq"; CIQ_TTL=0; CIQ_STALE_MAX=900
    export PS_FIX CIQ_GH CIQ_STATE_DIR CIQ_TTL CIQ_STALE_MAX
    mkdir -p "$TMP/ciq"
    ciq_verdict "$OR"; printf ' rc=%s' "$?" ) 2>/dev/null
}
tok="$(ciq_run)"
case "$tok" in *"queued=33"*) ok "(e5) NEW-PR arm: the same queue IS read (queued=33)" ;; *) bad "(e5) NEW-PR arm: the queue was not read (got: ${tok:-<empty>})" ;; esac
case "$tok" in *"runners=8"*) ok "(e6) …and the FLEET is the reading it uses (runners=8, not running=2)" ;; *) bad "(e6) …the runner count is not the fleet (got: ${tok:-<empty>})" ;; esac
case "$tok" in *"deep("*"rc=0"*) ok "(e7) …and NEW-PR production is STILL DEFERRED on it (deep(…) rc=0) — the exception is repair, not the queue" ;; *) bad "(e7) NEW-PR production was not deferred on a deep queue (got: ${tok:-<empty>})" ;; esac
case "$tok" in *"ceiling=16"*) ok "(e8) …with the ceiling derived from the FLEET: ceil(8*20/10)=16 < 33" ;; *) bad "(e8) the ceiling is not fleet-derived (got: ${tok:-<empty>})" ;; esac

# ⛔ THE DEFERRAL LEDGER STILL WORKS — the reason left to defer is the caller's LANE allowance, which
# is real capacity rather than a queue about somebody else's runners. A re-deferred row must not grow.
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass --max-spawn 0 >/dev/null; run_pass --max-spawn 0 >/dev/null
eq "$(cat "$STATE/prsick-deferred.tsv" 2>/dev/null | grep -c .)" "1" \
  "(e9) a PR deferred by the LANE allowance keeps ONE row across passes (no unbounded growth)"
out="$(run_pass)"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "(e10) …and dispatches as soon as the allowance exists"
eq "$(spawns)" "1" "(e11) exactly once (deferred-first + enumeration did not double it)"
eq "$(cat "$STATE/prsick-deferred.tsv" 2>/dev/null | grep -c .)" "0" "(e12) and its deferral row is cleared"


echo "══ (f) MUTATION — restore the OLD predicate (ceiling from in-progress jobs, applied to repair)"
# the mutation is applied to a COPY of the shipped module; nothing in-tree is touched
python3 - "$MOD" "$TMP/mut-nopolarity.sh" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
start = src.index("\nps_polarity() {") + 1
end = src.index("\n}\n", start) + 3          # the function's own closing brace
mut = src[:start] + "# MUTATED: ps_polarity deleted\n" + src[end:]
assert "ps_polarity() {" not in mut
open(sys.argv[2], "w").write(mut)
PY
[ -f "$TMP/mut-nopolarity.sh" ] && ok "the mutant was produced (ps_polarity deleted)" || bad "could not build the mutant"
reset_all; pulls_one 78 "$sha_wait"; wait_surface "$sha_wait"
c_token="$(token_of "$TMP/mut-nopolarity.sh" "$sha_wait" | cut -f1)"
[ "$c_token" = "WAIT" ] && bad "(c) still passes on the polarity-deleted mutant (got WAIT) — the test is vacuous" \
                        || ok "(c) FAILS on the mutant: no WAIT verdict (got '${c_token:-<empty>}')"
tok="$(pol_of "$TMP/mut-nopolarity.sh" "$TMP/rows-empty" 2>/dev/null)"
[ "$tok" = "NOREAD" ] && bad "(d) still passes on the polarity-deleted mutant (got NOREAD)" \
                      || ok "(d) FAILS on the mutant: the classifier is gone (got '${tok:-<empty>}')"


# ⛔ THE #2927 MUTANT: THE OLD PREDICATE, PUT BACK. `ceiling = ceil(in_progress*20/10)` — derived from
# the jobs EXECUTING, i.e. demand standing in for supply — applied to a REPAIR dispatch. It is
# self-contained (it reads the two counts and applies the old arithmetic) because the deleted
# `ps_queue_verdict` no longer exists to call. On the arm-(e1) feed (queued=33, running=2, fleet=8) it
# derives ceiling 4 and defers — which is exactly what the live cell did 41 times.
cat > "$TMP/oldpred.inc" <<'INC'
  # MUTATED (#2927 review): the OLD predicate — a ceiling derived from the IN-PROGRESS JOB COUNT,
  # applied to REPAIR work. Restored deliberately, to prove arm (e1) is not always-green.
  local _mq _mr
  _mq="$(ps_gh "repos/$repo/actions/runs?status=queued&per_page=1" 2>/dev/null | sed -n 's/.*"total_count":[ ]*\([0-9][0-9]*\).*/\1/p' | head -1)"
  _mr="$(ps_gh "repos/$repo/actions/runs?status=in_progress&per_page=1" 2>/dev/null | sed -n 's/.*"total_count":[ ]*\([0-9][0-9]*\).*/\1/p' | head -1)"
  if ps_is_num "${_mq:-}" && ps_is_num "${_mr:-}" && [ "${_mr:-0}" -ge 1 ] \
     && [ "${_mq:-0}" -gt "$(( (_mr * 20 + 9) / 10 ))" ]; then
    ps_defer_append "$repo" "$pr" "$sha" "$group"
    printf 'skip #%s: backpressure(q=%s,r=%s)\n' "$pr" "$_mq" "$_mr"
    return 1
  fi
INC
if [ ! -s "$TMP/oldpred.inc" ]; then
  bad "(f9) the injection body was not written — the mutation arm would prove nothing"
else
  python3 - "$MOD" "$TMP/mut-oldpredicate.sh" "$TMP/oldpred.inc" <<'PY'
import sys
src = open(sys.argv[1]).read()
inc = open(sys.argv[3]).read()
anchor = "  # \u2500\u2500 THE ROUTER'S ROW: IS A FIXER WHAT THIS HEAD NEEDS?"
assert anchor in src, "the injection anchor is gone — this mutation would silently no-op"
open(sys.argv[2], "w").write(src.replace(anchor, inc + "\n" + anchor, 1))
print("injected")
PY
fi
if [ ! -f "$TMP/mut-oldpredicate.sh" ]; then
  bad "(f9b) the old-predicate mutant was not produced — the mutation arm would prove nothing"
elif cmp -s "$MOD" "$TMP/mut-oldpredicate.sh"; then
  bad "(f9b) the old-predicate mutation did not apply (byte-identical mutant)"
elif ! bash -n "$TMP/mut-oldpredicate.sh" 2>/dev/null; then
  bad "(f9b) the old-predicate mutant does not parse — a broken mutant proves nothing"
else
  ok "(f9b) the old-predicate mutant was produced and parses"
  # CONTROL first: the SHIPPED module, driven exactly the same way, still dispatches.
  reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
  echo 33 > "$FIX/queued"; echo 2 > "$FIX/running"; echo 8 > "$FIX/runners"
  out="$(run_pass)"
  has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" \
    "(f10) CONTROL — the SHIPPED module dispatches the repair on the arm-(e1) feed, so (f11) is a mutation and not a restatement"
  eq "$(spawns)" "1" "(f10b) …and the control spawns exactly one"
  reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
  echo 33 > "$FIX/queued"; echo 2 > "$FIX/running"; echo 8 > "$FIX/runners"
  out="$(run_pass "$TMP/mut-oldpredicate.sh")"
  has "$out" "skip #77: backpressure(q=33,r=2)" \
    "(f11) MUTANT — the old predicate DEFERS the repair (q=33,r=2 => ceiling 4), so (e1) is not always-green"
  eq "$(spawns)" "0" "(f12) …and spawns nothing, which is the defect this change removes"
fi

echo "══ (g) the deferral ledger never resurrects a dead PR, and never starves the enumeration"
# a row for a MERGED/CLOSED PR (absent from the open listing) must be dropped, not dispatched
green_surface() { # <sha>
  printf '{"total_count":1,"check_runs":[{"id":1,"name":"unit","app":{"slug":"github-actions"},"status":"completed","conclusion":"success","details_url":""}]}\n' > "$FIX/surface-$1.json"
}
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\t%s\t%s\t%s\t%s\n' "$OR" 999 deadbeef1234 docs-lint fix/dead-999 >> "$STATE/prsick-deferred.tsv"
out="$(run_pass)"
has "$out" "#999 left the open set" "a deferral row for a PR that is no longer open is DROPPED, and said out loud"
no "$out" "dispatch fix-999" "no fixer is spawned for a merged/closed PR on a dead head"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "and the live red PR is still dispatched normally"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\t%s\t%s\t%s\t%s\n' "$OR" 77 0000000000aa docs-lint fix/sick-77 >> "$STATE/prsick-deferred.tsv"
out="$(run_pass)"
has "$out" "#77 head moved" "a row whose HEAD MOVED is dropped (a new head is new work)"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "and the NEW head is decided by the enumeration"
# starvation: 10 rows for GREEN PRs must not consume every pass's budget forever
reset_all
{ i=1; while [ "$i" -le 10 ]; do printf '%s\t%s\t%s\t%s\t%s\n' "$OR" "$i" "aaaa000$i" "?" "fix/g$i"; green_surface "aaaa000$i"; i=$((i+1)); done; } >> "$STATE/prsick-deferred.tsv"
{ printf '['; i=1; while [ "$i" -le 10 ]; do printf '{"number":%s,"head":{"sha":"aaaa000%s","ref":"fix/g%s","repo":{"full_name":"%s"}},"draft":false},' "$i" "$i" "$i" "$OR"; i=$((i+1)); done;
  printf '{"number":11,"head":{"sha":"%s","ref":"fix/sick-11","repo":{"full_name":"%s"}},"draft":false}]\n' "$sha_red" "$OR"; } > "$FIX/pulls.json"
red_surface "$sha_red"
run_pass >/dev/null
n="$(cat "$STATE/prsick-deferred.tsv" 2>/dev/null | grep -c .)"
[ "${n:-0}" -lt 10 ] && ok "decided ledger rows are DROPPED (ledger shrank to ${n:-0} from 10) — they cannot starve the pass" \
  || bad "the green ledger rows were never dropped (still ${n:-0}) — they will consume the budget every pass"
out="$(run_pass)"
has "$out" "dispatch fix-11" "the red PR BEHIND the ledger is reached on the next pass (the cursor advances)"

# ⚠️ the probe above must not depend on the file surviving: reset before the next case
reset_all

# (h) a SPAWN-GATE refusal is refunded — `fixgate-<PR>-<HEAD>` is `fix-one.sh`'s marker, and only the
# red-fixer role consumed it before; without the refund two load refusals read as "needs a human".
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
sha12="$(printf '%s' "$sha_red" | cut -c1-12)"
printf '2\n' > "$STATE/psick-77-$sha12"          # budget already exhausted by two prior attempts
: > "$STATE/fixgate-77-$sha_red"                  # …both of which were GATE refusals: no agent ran
out="$(run_pass)"
has "$out" "fixgate-77-$sha_red at head=$sha12 was not an attempt" "the refusal is REFUNDED and named (by the marker that proves it)"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "so the exhausted budget does not become a false 'needs a human'"
# non-vacuity: without the marker the SAME state is exhausted and nothing is dispatched
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12"
out="$(run_pass)"
has "$out" "skip #77: budget exhausted" "(control) with no refusal marker the budget binds and nothing is spawned"
eq "$(spawns)" "0" "(control) no spawn"

# ⛔ THE (i) ARM IS GONE WITH THE FUNCTION IT PINNED (#2927). It stubbed `ciq_verdict` and asserted
# `ps_queue_verdict`'s rc mapping (0=deep, 1=ok, 2=unknown). `ps_queue_verdict` no longer exists — this
# file reads no queue. The mapping is now driven against the SHIPPED `ci-queue.sh` by (e5)-(e8) above,
# where a stub cannot drift from the module; the module's own rc contract is covered by
# ci-queue.test.sh.

# (j) a FORK PR and a shell-ish ref are refused WITH A REASON (fix-one.sh would abort after the
# attempt was booked, which reads as 'needs a human' for a PR this queue can never fix).
reset_all; red_surface "$sha_red"
printf '[{"number":90,"head":{"sha":"%s","ref":"fix/from-a-fork","repo":{"full_name":"someone-else/repo"}},"draft":false}]\n' "$sha_red" > "$FIX/pulls.json"
out="$(run_pass)"
has "$out" "skip #90: fork PR" "a FORK PR is skipped, with the reason"
eq "$(spawns)" "0" "and nothing is spawned for it"
reset_all; red_surface "$sha_red"
printf '[{"number":91,"head":{"sha":"%s","ref":"evil;rm -rf /","repo":{"full_name":"%s"}},"draft":false}]\n' "$sha_red" "$OR" > "$FIX/pulls.json"
out="$(run_pass)"
has "$out" "skip #91: unsafe or empty branch name" "an unsafe ref is refused with the reason"
eq "$(spawns)" "0" "and no shell ever sees it"

reset_all


echo "══ (k) two ledger rows for one PR never spawn twice in one pass"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
ROW="$(printf '%s\t%s\t%s\t%s\t%s' "$OR" 77 "$sha_red" docs-lint fix/sick-77)"
printf '%s\n%s\n' "$ROW" "$ROW" >> "$STATE/prsick-deferred.tsv"
out="$(run_pass --max-spawn 5)"
eq "$(printf '%s\n' "$out" | grep -c 'RED #77 github-actions/docs-lint -> dispatch fix-77')" "1" \
  "exactly ONE dispatch for the duplicated PR (the drain has the same one-decision-per-PR guard)"
eq "$(spawns)" "1" "and exactly one spawn — not one per ledger row"
# and a re-deferral REPLACES the row instead of appending a second one. The deferral is driven by the
# LANE allowance (#2927): the queue is no longer a reason to defer a repair, and a fixture that used
# it would now dispatch instead of re-deferring.
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass --max-spawn 0 >/dev/null; run_pass --max-spawn 0 >/dev/null
eq "$(cat "$STATE/prsick-deferred.tsv" | grep -c .)" "1" "a re-deferred PR keeps ONE row across passes (no unbounded growth)"

echo "══ (l) a malformed listing is a FAILED CALL — it must not wipe the ledger or the attempt caps"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
sha12b="$(printf '%s' "$sha_red" | cut -c1-12)"
printf '%s\t%s\t%s\t%s\t%s\n' "$OR" 77 "$sha_red" docs-lint fix/sick-77 >> "$STATE/prsick-deferred.tsv"
printf '1\n' > "$STATE/psick-77-$sha12b"
printf '[{"number":5,"head":["oops"]}]\n' > "$FIX/pulls.json"     # head is a LIST, not an object
out="$(run_pass)"; rc=$?
eq "$rc" "2" "the pass reports rc=2 (a parse failure is not an empty repo)"
has "$out" "could NOT be parsed" "and names the parse failure"
no "$out" "left the open set" "no PR is declared merged/closed from a parse failure"
eq "$(cat "$STATE/prsick-deferred.tsv" | grep -c .)" "1" "the deferral ledger SURVIVES"
[ -f "$STATE/psick-77-$sha12b" ] && ok "the per-head attempt cap SURVIVES (an auto-repair loop guard)" \
  || bad "the attempt cap was deleted by a parse failure"
# a non-list page (the runs shape) must not become a row for PR 0
printf '{"total_count":0,"workflow_runs":[]}\n' > "$FIX/pulls.json"
out="$(run_pass)"; rc=$?
eq "$rc" "2" "a non-list payload is a parse failure too"
no "$out" "dispatch fix-0" "and PR 0 is never decided"

echo "══ (m) the other 'no agent ran' marker — fixbail (a cross-box CAS refusal) — is refunded too"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12b"
: > "$STATE/fixbail-77-$sha_red"
out="$(run_pass)"
has "$out" "fixbail-77-$sha_red at head=$sha12b was not an attempt" "a bail is not an attempt"
has "$out" "dispatch fix-77" "so the budget does not become a false 'needs a human'"

echo "══ (n) the holder read asks the PER-HEAD claim (a peer fixing this head), not only the landing key"
cat > "$TMP/headclaim.sh" <<'HC'
claim_head_preflight() { printf 'a claim on PR #%s at %s is held by boxB (held-by-live)' "$2" "${3:0:12}"; return 1; }
HC
hc="$( . "$MOD"; . "$TMP/stubs.sh"; . "$TMP/headclaim.sh"; ps_held "$OR" 77 "$sha_red" )"; hcrc=$?
eq "$hcrc" "0" "a live PER-HEAD claim reads as HELD"
has "$hc" "held by boxB" "and the holder is named"
# …while the same PR with no per-head claim is free (the stub registry says CLEAN)
fc="$( . "$MOD"; . "$TMP/stubs.sh"; ps_held "$OR" 77 "$sha_red" )"; fcrc=$?
eq "$fcrc" "1" "(control) with no per-head claim the PR reads as FREE"

echo "══ (o) the brief carries the head it was made at, so a later fixer can tell it is stale"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass >/dev/null
has "$(cat "$STATE/sickbrief-77.md")" "head12: $sha12b" "the brief records the 12-char head the fixer compares"

reset_all


# ⛔ (p) IS GONE WITH THE PREDICATE IT TESTED (#2927). It drove the queue read's ONE corroborating
# re-read: measured 2026-10-22 the queued endpoint answered a valid 36-byte `{"total_count":0}` while
# ~70 runs were queued (six samples: 70,70,0,70,70,70), and a zero is the one reading that OPENS a
# gate. That arm lived in the `ps_queue_verdict` fallback, which this file no longer has; the repo's
# queue read is `ci-queue.sh`'s alone now, and its own defence is the cache/staleness/UNKNOWN
# machinery covered by ci-queue.test.sh. The measurement is kept here because it is about the
# ENDPOINT, not about this file: do not treat a single zero from it as an empty queue.
reset_all


echo "══ (q) a FIRST pass on a fresh state dir keeps its deferral (the writes need the directory)"
reset_all; rm -rf "$STATE"; pulls_one 77 "$sha_red"; red_surface "$sha_red"
out="$(run_pass --max-spawn 0)"
no "$out" "No such file or directory" "the pass does not write into a directory it never created"
eq "$(cat "$STATE/prsick-deferred.tsv" 2>/dev/null | grep -c .)" "1" "and the deferred item is actually recorded on the FIRST pass"

reset_all


echo "══ (r) the capacity lever: --max-spawn 0 defers (and keeps the row) instead of spawning"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
out="$(run_pass --max-spawn 0)"
has "$out" "no spawn slot this pass (dispatched=0 allowance=0) — deferred" "an exhausted allowance DEFERS with the reason"
eq "$(spawns)" "0" "and spawns nothing"
eq "$(cat "$STATE/prsick-deferred.tsv" 2>/dev/null | grep -c .)" "1" "the deferred item keeps its place (never dropped)"
# and the allowance is honoured per PASS, not per PR
reset_all; printf '[{"number":77,"head":{"sha":"%s","ref":"fix/sick-77","repo":{"full_name":"%s"}},"draft":false},{"number":78,"head":{"sha":"%s","ref":"fix/sick-78","repo":{"full_name":"%s"}},"draft":false}]' \
  "$sha_red" "$OR" "$sha_red" "$OR" > "$FIX/pulls.json"; red_surface "$sha_red"
out="$(run_pass --max-spawn 1)"
eq "$(spawns)" "1" "an allowance of 1 spawns exactly one fixer, however many PRs are red"
has "$out" "no spawn slot this pass (dispatched=1 allowance=1)" "and the second one is deferred, not dropped"

echo "══ (s1) dual-booked fixbail (spendcount present): refunded ONCE, stamped psick-refunded, survives for refund_bailed_fixer"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12b"
printf 'fixcount\n' > "$STATE/spendcount-77-$sha_red"
: > "$STATE/fixbail-77-$sha_red"
out="$(run_pass)"
has "$out" "fixbail-77-$sha_red at head=$sha12b was not an attempt" "(s1) the bail is refunded for THIS role"
[ -f "$STATE/fixbail-77-$sha_red" ] && ok "(s1) and the marker SURVIVES for refund_bailed_fixer (which restores the reviewer's findings)" \
  || bad "(s1) the fixbail marker was DELETED — the reviewer's findings and fixcount refund are now unrecoverable"
eq "$(cat "$STATE/fixbail-77-$sha_red" 2>/dev/null)" "psick-refunded" "(s1) marker carries idempotent psick-refunded stamp"
# Second pass with the same stamped marker must NOT double-decrement psick budget (budget is back at cap=2)
out2="$(run_pass)"
no "$out2" "was not an attempt" "(s1) second pass with psick-refunded stamp does NOT double-decrement"
eq "$(spawns)" "1" "(s1) second pass spawns nothing (cap=2 holds)"
# A later bail truncates via ': >' and re-arms cleanly
: > "$STATE/fixbail-77-$sha_red"
out3="$(run_pass)"
has "$out3" "fixbail-77-$sha_red at head=$sha12b was not an attempt" "(s1) later truncated ': >' fixbail re-arms refund cleanly"
eq "$(spawns)" "2" "(s1) re-armed bail refunds 2 -> 1 and dispatches"

echo "══ (s2) psick-only fixbail (no spendcount/fixspend): refunded ONCE and unlinked so pass 2 never double-decrements"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12b"
: > "$STATE/fixbail-77-$sha_red"
out="$(run_pass)"
has "$out" "fixbail-77-$sha_red at head=$sha12b was not an attempt" "(s2) psick-only bail is refunded"
[ ! -f "$STATE/fixbail-77-$sha_red" ] && ok "(s2) and unlinked when no spendcount/fixspend sibling exists" \
  || bad "(s2) psick-only fixbail marker leaked on disk"
eq "$(spawns)" "1" "(s2) refunded 2 -> 1 and dispatched once"
out2="$(run_pass)"
no "$out2" "was not an attempt" "(s2) second pass does not double-decrement"
eq "$(spawns)" "1" "(s2) second pass hits cap=2 with zero extra spawns"
# control: with nothing booked by this role, a bail marker is neither consumed nor refunded
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
: > "$STATE/fixbail-77-$sha_red"
out="$(run_pass)"
no "$out" "was not an attempt" "(control) with no counter at this head, this role does not claim the marker"
[ -f "$STATE/fixbail-77-$sha_red" ] && ok "(control) and does not delete it" || bad "(control) a marker it never booked was deleted"
eq "$(spawns)" "1" "(control) and the PR is still dispatched normally"

# ⛔ (t) IS GONE WITH `ps_queue_verdict` (#2927). It proved that a delegated verdict answering rc=1
# with NO measured numbers is UNKNOWN rather than a dispatch — the arm that is now `ci-queue.sh`'s
# `ciq_ci_allowed` (it refuses anything but a measured ok), covered there as (c9)/(c10).

echo "══ (u) an EMPTY (but well-formed) listing never prunes the ledger or the attempt caps"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\t%s\t%s\t%s\t%s\n' "$OR" 77 "$sha_red" docs-lint fix/sick-77 >> "$STATE/prsick-deferred.tsv"
printf '1\n' > "$STATE/psick-77-$sha12b"
printf '[]\n' > "$FIX/pulls.json"
out="$(run_pass)"; rc=$?
eq "$rc" "0" "an empty listing is not an error"
has "$out" "came back EMPTY while 1 deferral row(s) exist" "and it is SAID OUT LOUD"
no "$out" "left the open set" "no PR is declared merged/closed from it"
eq "$(cat "$STATE/prsick-deferred.tsv" | grep -c .)" "1" "the ledger SURVIVES"
[ -f "$STATE/psick-77-$sha12b" ] && ok "the per-head attempt cap SURVIVES" || bad "the attempt cap was pruned by an empty listing"
eq "$(spawns)" "0" "and nothing is dispatched from an empty listing"

reset_all

echo "══ (v) THE REVIEW-REJECTION SOURCE (#4011): a recorded not-clean verdict becomes a fix lane, by itself"
# ⛔ WHAT THIS SECTION IS FOR. Measured 2026-11-10 on this repo's own PR #3698: a reviewer recorded
# `not-clean` at the head, an agent NOTICED and dispatched a fixer by hand, the fix pushed, and another
# review ran — two of four steps agent-driven. Nothing in the fleet consumed the verdict: auto-rail
# classifies it `rejected` and skips, and the controller's fixer arm only reads `needsfix-<PR>-<head>`,
# which only `merge-one.sh` writes. So every assertion below is on (a) the decision line, (b) the spawn
# actually recorded, (c) the brief's content, and (d) the escalation actually posted.
rec_write() { # <pr> <sha> <verdict> [<findings>]
  mkdir -p "$TMP/records"
  printf '{"pr":%s,"head_sha":"%s","mint":"fresh","evidence":"comment:4242","findings":%s,"verdict":"%s","repo":"%s","reviewed_at":"2026-11-10T00:00:00Z"}\n' \
    "$1" "$2" "${4:-0}" "$3" "$OR" > "$TMP/records/example-repo-$1.json"
}
sha12r="$(printf '%s' "$sha_red" | cut -c1-12)"

# (v1) THE TRIGGER. No check-surface fixture is written at all, so the surface read FAILS — the dispatch
# must come from the verdict alone, which is what proves an agent is not needed in the loop.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 3
out="$(run_pass)"
has "$out" "REJECTED #77 findings=3 -> dispatch fix-77" "a recorded not-clean verdict produces a fix lane with no agent in the loop"
eq "$(spawns)" "1" "exactly one fixer spawned"
eq "$(cat "$TMP/spawns.log" 2>/dev/null)" "fix-77" "under the name every census/reaper already knows (fix-77)"
b="$STATE/reviewbrief-77.md"
[ -f "$b" ] && ok "the work item carries a review brief" || bad "no review brief at $b"
has "$(cat "$b" 2>/dev/null)" "head12: $sha12r" "the brief is bound to the head it was generated at"
has "$(cat "$b" 2>/dev/null)" "open findings: 3" "the brief carries the count the RECORDER recorded"
has "$(cat "$b" 2>/dev/null)" "comment:4242" "…and names the reviewer's own artifact"
has "$(cat "$b" 2>/dev/null)" "verdict: not-clean" "…and the verdict that caused the dispatch"
eq "$(printf '%s\n' "$out" | grep -c '^REJECTED #77 findings=3 -> dispatch fix-77$')" "1" \
  "the decision line is printed exactly ONCE (the surface path is not reached for a rejected head)"

# (v2) A CLEAN VERDICT STARTS NOTHING — criterion 3, and the control that keeps the arm from reading any
# non-negative verdict as "not clean enough".
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" clean 0
out="$(run_pass)"
eq "$(spawns)" "0" "a CLEAN verdict starts NO fix lane"
no "$out" "REJECTED" "and the arm stays silent (a clean head is not this source's work)"
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" clean-micro 0
out="$(run_pass)"
eq "$(spawns)" "0" "…nor does clean-micro (the rail's own accepted family)"
no "$out" "REJECTED" "…and again no REJECTED line"

# (v3) A VERDICT IS ABOUT ONE REVISION. A record whose head is not the live head is STALE and must not
# dispatch: the findings were addressed by whatever moved the head, and the new head gets its own review.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 9999aaaa not-clean 2
out="$(run_pass)"
eq "$(spawns)" "0" "a verdict recorded at an OLDER head is NOT acted on (a push re-arms the fix)"
no "$out" "REJECTED" "…and the arm does not even talk about it (rc 2 falls through silently)"

# (v4) CAP: N attempts at a head, then STOP **and** ESCALATE — on the PR, once.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
run_pass >/dev/null; run_pass >/dev/null
eq "$(spawns)" "2" "two fixer attempts are spent at this head (PS_MAX_TRIES=2), then the cap binds"
out="$(run_pass)"
has "$out" "skip #77: review-fix budget exhausted (2/2 fixer attempts at head=$sha12r)" "the third pass hits the cap and NAMES it"
eq "$(spawns)" "2" "and nothing is spawned past the cap"
eq "$(cat "$STATE/parked-77" 2>/dev/null)" "$sha_red" "the head is PARKED (the harness's own 'needs a human' state)"
# ⛔ AND THE PARK NAMES ITS AUTHOR, WITH THE HEAD (agent-infra#4120 review, P3): this file is one of
# the three writers the controller's parked-guard reads, and a stamp that does not name its head is
# PR-LIFETIME — it would still be read at a LATER head and attribute a human's park to the machine.
eq "$(cat "$STATE/parkorigin-77" 2>/dev/null)" "$sha_red harness" "…and it stamps its author as '<head> harness' (the guard trusts it only at that head)"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "still unfixed after 2 fixer attempt(s)" "the park reason says what happened, in the operator's words"
eq "$(grep -c 'prsick-review-fix-cap' "$FIX/comment-posts.log" 2>/dev/null)" "1" "exactly ONE escalation comment was posted on the PR"
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "prsick-review-fix-cap:$sha12r" "…tagged by head, so a repeat pass cannot duplicate it"
# ⛔ THE RE-ARM FACT MUST MATCH THE BOUND (fresh-context review, P2, verified against this repo's
# `merge-one.sh` [rrceiling]: "A push does NOT re-arm this book (it is cumulative across heads)").
# BOUND 1's budget is keyed on the TREE, so a push IS its remedy — pinned here as the positive half.
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "a **push re-arms it**" "BOUND 1's escalation names the push as the remedy (true: this budget is keyed on the tree)"
# ⛔ THE MANUAL REMEDY MUST NAME THE COUNTER THAT HOLDS THE BOUND (fresh-context review, P2, verified):
# the bound is `psick-<PR>-<sha12>`, so a remedy that removed only the park pair re-parks on the very
# next pass. Both the parkreason and the PR comment must carry the counter path.
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "psick-77-$sha12r" "BOUND 1's parkreason names the counter that actually holds the bound"
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "psick-77-$sha12r" "…and so does the PR comment, so following it actually clears the bound"
# ⛔ AND BOTH PUBLISHED LIFTS NAME `parkorigin-77` (fresh-context review, P2, agent-infra#4126 round 8).
# This file is a THIRD writer of the park pair, so it stamps `parkorigin-<PR>` = `<head> harness` beside
# the reason it writes (below) — and the controller's parked-guard lets a surviving `harness` stamp
# OUTRANK a later hand-written reason at that same head. A published lift that omits the stamp is
# therefore worse than no lift: the operator clears what it names, re-parks by hand, and the machine
# park still wins. Driven from the SHIPPED body, so dropping the file from either string reds these.
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "parkorigin-77" "BOUND 1's PR comment removes parkorigin-<PR> too (a surviving 'harness' stamp outranks the human park the recipe invites)"
out="$(run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "a later pass reads the park, not the cap"
eq "$(grep -c 'prsick-review-fix-cap' "$FIX/comment-posts.log" 2>/dev/null)" "1" "and posts NO second comment"

# (v4b) A DRY RUN IS READ-ONLY AT THE BOUNDS TOO — it must not park a head and must not post a PR
# comment (fresh-context review, P2, verified). `report` is documented as "read-only; never spawns", and
# the bounds are evaluated BEFORE the dispatch's own dry-run guard, so this case is what proves the
# preview cannot reach the two side effects the cap path owns.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
printf '2\n' > "$STATE/psick-77-$sha12r"              # the head is ALREADY at its repair cap
out="$(PS_DRY_RUN=1 run_pass)"
has "$out" "would-park-and-escalate at the cap (dry-run" "at the cap a dry run ANNOUNCES the park it would do"
[ -s "$STATE/parked-77" ] && bad "a dry run must not park the head" || ok "the cap path writes NO park in a dry run"
[ -s "$FIX/comment-posts.log" ] && bad "a dry run must not post an escalation comment" || ok "the cap path posts NO PR comment in a dry run"
eq "$(spawns)" "0" "…and spawns nothing"
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 1
printf '10\n' > "$STATE/reviewround-77"
out="$(PS_DRY_RUN=1 run_pass)"
has "$out" "would-park-and-escalate at the review-round ceiling" "at the ceiling a dry run ANNOUNCES the park it would do"
[ -s "$STATE/parked-77" ] && bad "a dry run must not park the head at the ceiling" || ok "the ceiling path writes NO park in a dry run"
[ -s "$FIX/comment-posts.log" ] && bad "a dry run must not post an escalation comment at the ceiling" || ok "the ceiling path posts NO PR comment in a dry run"

# (v4c) THE ESCALATION IS POSTED **BEFORE** THE HEAD IS PARKED (fresh-context review, P2, verified).
# `ps_gates` refuses a head parked at this sha, so parking first meant one failed POST lost the only
# PR-visible artifact for ever. Proved by a POST that fails: the head must stay UNPARKED, and a later
# pass (post restored) must then escalate AND park. The tag check is what makes the retry duplicate-free.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
printf '2\n' > "$STATE/psick-77-$sha12r"              # the head is ALREADY at its repair cap
touch "$FIX/fail-post"
out="$(run_pass)"
has "$out" "the escalation could NOT be posted" "a failed POST is NAMED, not swallowed"
# ⛔ AND THE CAUSE ITSELF REACHES THE LOG (fresh-context review, P3, verified): both call sites used to
# pipe `ps_review_escalate` to `/dev/null`, and the reorder means no parkreason is written on this path,
# so the cause existed NOWHERE — while the failure line told the operator to "see above" for a line that
# was never printed. Asserting the CAUSE (not just the verdict) is what pins it.
has "$out" "escalate: the comment could not be posted" "the failure's OWN cause reaches the log, not just a 'could not post' verdict"
[ -s "$STATE/parked-77" ] && bad "a head must NOT be parked when the escalation could not be posted" \
  || ok "the head stays UNPARKED, so the next pass can retry the escalation"
rm -f "$FIX/fail-post"
out="$(run_pass)"
eq "$(grep -c 'prsick-review-fix-cap' "$FIX/comment-posts.log" 2>/dev/null)" "1" "the retry posts the escalation exactly once"
eq "$(cat "$STATE/parked-77" 2>/dev/null)" "$sha_red" "…and only THEN is the head parked"

# (v4d) A PARTIAL PARK WRITE LANDS **NO** PARK (fresh-context review, P3, agent-infra#4126 round 9).
# Both bounds used to write the three park files INDEPENDENTLY, with the author FIRST and the reason LAST
# (`2>/dev/null || true` on each, and this file is `set -u` only), so a failed reason write left
# `parkorigin-<head> harness` over whatever reason was ALREADY on disk — possibly a HUMAN's — plus a
# `parked-<PR>` at this head. The controller's parked-guard then reads `harness` at this head and REBASES
# A HEAD A HUMAN FROZE: the marker's one forbidden direction, reached through the very `state/` hazard
# this file prints remedies for. Driven by making the reason path unwritable (a stray DIRECTORY at its
# name). Non-vacuity: (v4)/(v5) drive the same calls with writable paths and the three files DO land, so
# only the failure path can red these rows.
for _bound in cap ceiling; do
  reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
  if [ "$_bound" = "cap" ]; then printf '2\n' > "$STATE/psick-77-$sha12r"; else printf '10\n' > "$STATE/reviewround-77"; fi
  mkdir -p "$STATE/parkreason-77"          # the reason CANNOT be written; author+head still can
  out="$(run_pass)"
  [ -e "$STATE/parkorigin-77" ] \
    && bad "($_bound) a failed reason write still stamped parkorigin-77=[$(cat "$STATE/parkorigin-77" 2>/dev/null)] — a surviving human reason would be attributed to the harness and its head rebased" \
    || ok "($_bound) a park whose reason CANNOT be written lands NO author stamp (a half-park would outrank the reason it never wrote)"
  [ -e "$STATE/parked-77" ] \
    && bad "($_bound) a failed reason write still PARKED the head ($(cat "$STATE/parked-77" 2>/dev/null)) — the park is in force with a stale reason" \
    || ok "($_bound) …and it does not park the head either (a park with no reason of its own is never landed)"
  has "$out" "NO park was landed" "($_bound) and the skip line SAYS the park did not land, instead of implying it did"
  has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "prsick-review-fix-cap:$sha12r" \
    "($_bound) the PR-visible escalation is still posted — the park failed, the operator still hears about it"
done

# (v5) THE CEILING IS THE RECORDED ONE (`state/reviewround-<PR>`, agent-infra#3441), not an invented
# bound: at the ceiling a fixer would push a head whose review is refused by that same ceiling, so no
# fixer is spent — and it says so.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 1
printf '10\n' > "$STATE/reviewround-77"
out="$(run_pass)"
has "$out" "skip #77: review-round ceiling spent (rounds=10/10)" "a PR at MAX_REVIEW gets no fixer (the fix's review could not be bought)"
eq "$(spawns)" "0" "and nothing is spawned"
eq "$(cat "$STATE/parked-77" 2>/dev/null)" "$sha_red" "the head is parked, naming the ceiling"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "review-round ceiling" "…in the reason a human reads"
# ⛔ THE CEILING HALF, WHICH IS WHERE THE FIXED PARAGRAPH WAS FALSE. `state/reviewround-<PR>` is
# CUMULATIVE ACROSS HEADS, so "a push re-arms it" told the operator to do the one thing that does not
# work — and the parkreason is the only in-band remedy they see. Both directions pinned: the true
# remedy present, the false one absent.
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "PUSH DOES NOT RE-ARM IT" "…and names the TRUE remedy for THIS bound (the book is cumulative across heads)"
no  "$(cat "$STATE/parkreason-77" 2>/dev/null)" "re-arms it" "…not the false 'a push re-arms it' (verified against merge-one.sh's [rrceiling] park)"
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "a push does NOT re-arm this one" "the ceiling's PR comment says a push does NOT re-arm the review-round book"
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "parkorigin-77" "…and the ceiling's lift removes parkorigin-<PR> as well (same reason as BOUND 1: the stamp outranks a human park at that head)"
no  "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "re-arms both the per-head attempt budget and the review round" "…and the one fixed paragraph that claimed a push re-arms BOTH bounds is gone"
# ⛔ THE "WHAT HAPPENED" SENTENCE MUST MATCH THIS BOUND TOO (fresh-context review, P2, verified). The
# ceiling returns BEFORE the brief and before the spawn — this very case asserts `spawns=0` two lines
# above — so a comment still saying "this queue dispatched a fixer lane automatically" contradicts the
# run that posted it and reads a spent ROUND as a fixer that could not fix.
has "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "No fixer was dispatched for this head" "the ceiling's comment says what actually happened (no fixer was spent)"
no  "$(cat "$FIX/comment-posts.log" 2>/dev/null)" "dispatched a fixer lane automatically" "…and does NOT claim a fixer ran (the constant paragraph that lied to the operator is gone)"
# ⛔ MAX_REVIEW=0 IS REPORT-ONLY (the MAX_REVIEW_TRIES idiom), so the ceiling is DISABLED — a box
# configured to buy no reviews must not refuse a repair on a budget it never configured.
reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 1
printf '10\n' > "$STATE/reviewround-77"
out="$(PS_MAX_REVIEW=0 run_pass)"
has "$out" "REJECTED #77 findings=1 -> dispatch fix-77" "(control) MAX_REVIEW=0 is report-only: the ceiling does not refuse"
eq "$(spawns)" "1" "…and the fixer is spent"

# (v6) THE BRIEF CONTRACT IS CHECKED BEFORE THE SPAWN — criterion 4, both directions.
# positive: the SHIPPED contract renders, exit 0 (NOT the gate's 80 = "refused").
bgrc="$( . "$MOD"; brief_gate_probe >/dev/null 2>&1; echo $? )"
eq "$bgrc" "0" "the shipped fixer contract renders on this box (brief-gate.sh --section fixer ⇒ exit 0, not 80)"
m="$(mut noBrief 'bash "$c" --section fixer >/dev/null 2>&1 || return $?' 'return 80')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 1
  out="$(run_pass "$m")"
  has "$out" "skip #77: brief-gate.sh --section fixer REFUSED (exit 80)" "a box whose contract cannot render REFUSES, by name"
  eq "$(spawns)" "0" "…and spends no lane on a fixer whose brief lost its mandate"
else bad "could not build the (v6) mutant"; fi

# (v7) THE ARM RUNS BEFORE THE CHECK SURFACE (a rejected head is work whatever CI says), exactly once.
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"; rec_write 77 "$sha_red" not-clean 2
out="$(run_pass)"
has "$out" "REJECTED #77 findings=2 -> dispatch fix-77" "a red head that is ALSO rejected takes the review reason"
no "$out" "RED #77" "…and is not dispatched a second time for the red"
eq "$(spawns)" "1" "one spawn, one reason"

# (v8) A RECORD THAT CANNOT BE READ IS NAMED, never silently treated as absent.
reset_all; pulls_one 77 "$sha_red"; mkdir -p "$TMP/records"
printf '{not json\n' > "$TMP/records/example-repo-77.json"
out="$(run_pass)"
has "$out" "the review record is present but UNREADABLE" "an unparseable record is reported, not read as 'no record'"
eq "$(spawns)" "0" "and no fixer is spent on a verdict nobody can read"

reset_all

echo "══ (w) CI-red PS_MAX_TRIES exhaustion parks atomically (#4754)"
sha12w="$(printf '%s' "$sha_red" | cut -c1-12)"

# (w1) happy path: PS_MAX_TRIES=2 -> 2 spawns, 3rd pass parks reason -> origin -> head, no PR comment
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass >/dev/null; run_pass >/dev/null
eq "$(spawns)" "2" "(w1) two CI-red fixer attempts spend the per-head budget (PS_MAX_TRIES=2)"
out="$(run_pass)"
has "$out" "skip #77: budget exhausted (2/2 fixer attempts at head=$sha12w) — needs a human" \
  "(w1) 3rd pass prints the budget-exhausted line"
eq "$(spawns)" "2" "(w1) no 3rd fixer spawned"
eq "$(cat "$STATE/parked-77" 2>/dev/null)" "$sha_red" "(w1) parked-77 records the exhausted head"
eq "$(cat "$STATE/parkorigin-77" 2>/dev/null)" "$sha_red harness" "(w1) parkorigin-77 stamps '<head> harness'"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "CI still red (github-actions/docs-lint)" "(w1) parkreason-77 names failing check group"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "after 2 fixer attempt(s)" "(w1) parkreason-77 names attempt count"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "PS_MAX_TRIES=2" "(w1) parkreason-77 names normalized PS_MAX_TRIES"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "a push re-arms it" "(w1) parkreason-77 notes tree-keyed push re-arm"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "psick-77-$sha12w" "(w1) parkreason-77 lift names psick-<PR>-<sha12>"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "parked-77" "(w1) parkreason-77 lift names parked-<PR>"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "parkreason-77" "(w1) parkreason-77 lift names parkreason-<PR>"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "parkorigin-77" "(w1) parkreason-77 lift names parkorigin-<PR>"
[ ! -s "$FIX/comment-posts.log" ] && ok "(w1) CI-red exhaustion posts NO PR comment" \
  || bad "(w1) CI-red exhaustion unexpectedly posted a PR comment"

# (w2) subsequent pass at same head reads parked-77
out="$(run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "(w2) subsequent pass reads parked-77 and skips"
eq "$(spawns)" "2" "(w2) still no extra spawn while parked at this head"

# (w3) push to a new head re-arms automatically
pulls_one 77 "$sha_wait"; red_surface "$sha_wait"
out="$(run_pass)"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "(w3) pushing a new head re-arms automatically"
eq "$(spawns)" "3" "(w3) fixer spawns on the new head"

# (w4) manual 4-file lift re-arms at the SAME head
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass >/dev/null; run_pass >/dev/null; run_pass >/dev/null
eq "$(cat "$STATE/parked-77" 2>/dev/null)" "$sha_red" "(w4) precondition: same head is parked"
rm -f "$STATE/psick-77-$sha12w" "$STATE/parked-77" "$STATE/parkreason-77" "$STATE/parkorigin-77"
out="$(run_pass)"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "(w4) manual 4-file lift re-arms the same head"
eq "$(spawns)" "3" "(w4) fixer re-dispatches at the same head after manual lift"

# (w5) PS_DRY_RUN=1 is completely read-only at CI cap AND on unparked refund paths
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12w"
out="$(PS_DRY_RUN=1 run_pass)"
has "$out" "RED #77 github-actions/docs-lint -> would-park at the cap (dry-run: no park written)" \
  "(w5a) dry-run announces CI cap park without mutating disk"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && ok "(w5a) dry-run writes NONE of parked/parkorigin/parkreason" \
  || bad "(w5a) dry-run wrote a park file on disk"
eq "$(spawns)" "0" "(w5a) dry-run spawns nothing"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12w"
: > "$STATE/fixgate-77-$sha_red"
out="$(PS_DRY_RUN=1 run_pass)"
[ -f "$STATE/fixgate-77-$sha_red" ] && ok "(w5b) dry-run leaves fixgate marker untouched on unparked head" \
  || bad "(w5b) dry-run deleted fixgate marker"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w5b) dry-run does not decrement psick counter"
[ ! -e "$STATE/parked-77" ] && ok "(w5b) dry-run does not park unparked head" || bad "(w5b) dry-run wrote parked-77"
eq "$(spawns)" "0" "(w5b) dry-run unparked spawns nothing"

# (w6) PS_MAX_TRIES=0 is disabled/report-only (no spawns, no park); invalid PS_MAX_TRIES normalizes to 2
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
out="$(PS_MAX_TRIES=0 run_pass)"
has "$out" "PS_MAX_TRIES=0 — nothing spawned, nothing parked" "(w6a) PS_MAX_TRIES=0 disables fixer without parking"
eq "$(spawns)" "0" "(w6a) PS_MAX_TRIES=0 spawns nothing"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && ok "(w6a) PS_MAX_TRIES=0 writes NONE of parked/parkorigin/parkreason" \
  || bad "(w6a) PS_MAX_TRIES=0 unexpectedly wrote park files"
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
PS_MAX_TRIES=abc run_pass >/dev/null; PS_MAX_TRIES=abc run_pass >/dev/null
out="$(PS_MAX_TRIES=abc run_pass)"
eq "$(spawns)" "2" "(w6b) invalid PS_MAX_TRIES=abc normalizes to cap 2"
has "$out" "budget exhausted (2/2" "(w6b) invalid PS_MAX_TRIES reports normalized 2/2 cap"
has "$(cat "$STATE/parkreason-77" 2>/dev/null)" "PS_MAX_TRIES=2" "(w6b) parkreason records normalized PS_MAX_TRIES=2"

reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
printf '2\n' > "$STATE/psick-77-$sha12w"; printf '10\n' > "$STATE/reviewround-77"
out="$(PS_MAX_TRIES=0 run_pass)"
has "$out" "PS_MAX_TRIES=0 — nothing spawned, nothing parked" "(w6c) PS_MAX_TRIES=0 disables review-fix arm without escalating or parking (even at cap+ceiling)"
eq "$(spawns)" "0" "(w6c) PS_MAX_TRIES=0 review-fix spawns nothing"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && ok "(w6c) PS_MAX_TRIES=0 review-fix writes NONE of parked/parkorigin/parkreason" \
  || bad "(w6c) PS_MAX_TRIES=0 review-fix unexpectedly wrote park files"
[ ! -s "$FIX/comment-posts.log" ] \
  && ok "(w6c) PS_MAX_TRIES=0 review-fix posts zero PR comments" \
  || bad "(w6c) PS_MAX_TRIES=0 review-fix unexpectedly posted a PR comment"

reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
printf '2\n' > "$STATE/psick-77-$sha12w"; : > "$STATE/fixgate-77-$sha_red"
out="$(PS_MAX_TRIES=0 PS_DRY_RUN=1 run_pass)"
has "$out" "PS_MAX_TRIES=0 — nothing spawned, nothing parked" "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 parity on review-fix arm"
eq "$(spawns)" "0" "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 spawns nothing"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && ok "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 writes no park files" \
  || bad "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 wrote park files"
[ ! -s "$FIX/comment-posts.log" ] \
  && ok "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 posts zero PR comments" \
  || bad "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 posted PR comments"
[ -f "$STATE/fixgate-77-$sha_red" ] \
  && ok "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 leaves fixgate marker untouched" \
  || bad "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 consumed fixgate"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w6d) PS_MAX_TRIES=0 + PS_DRY_RUN=1 preserves psick counter"

# (w7) partial-write failures across all 3 files + step-2/step-3 rollback (and zero bash redirect stderr leaks)
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12w"; mkdir -p "$STATE/parkreason-77"
out="$(run_pass)"
has "$out" "NO park was landed" "(w7a) stray dir at parkreason-77 fails cleanly"
no "$out" "Is a directory" "(w7a) no bash redirect stderr leak on parkreason-77 dir"
[ -d "$STATE/parkreason-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parked-77" ] \
  && ok "(w7a) failed step-1 keeps pre-existing parkreason-77 and lands neither parkorigin nor parked" \
  || bad "(w7a) failed step-1 deleted parkreason or left orphan origin/parked"

reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12w"; mkdir -p "$STATE/parkorigin-77"
out="$(run_pass)"
has "$out" "NO park was landed" "(w7b) stray dir at parkorigin-77 fails cleanly"
no "$out" "Is a directory" "(w7b) no bash redirect stderr leak on parkorigin-77 dir"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && ok "(w7b) failed step-2 parkorigin-77 rolls back parkreason-77 and writes no parked-77" \
  || bad "(w7b) failed step-2 left orphan parkreason-77 or parked-77"

reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '2\n' > "$STATE/psick-77-$sha12w"; mkdir -p "$STATE/parked-77"
out="$(run_pass)"
has "$out" "NO park was landed" "(w7c) stray dir at parked-77 fails cleanly"
no "$out" "Is a directory" "(w7c) no bash redirect stderr leak on parked-77 dir"
[ ! -f "$STATE/parked-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && ok "(w7c) failed step-3 parked-77 rolls back both parkorigin-77 and parkreason-77" \
  || bad "(w7c) failed step-3 left orphan parkorigin-77 or parkreason-77"

# (w8) ps_gates park refund-lift boundaries
# (w8a) human park stands even if parkreason happens to contain matching tokens + fixbail exists
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\n' "$sha_red" > "$STATE/parked-77"
printf '%s %s\n' "$sha_red" "human" > "$STATE/parkorigin-77"
printf 'human froze this head (PS_MAX_TRIES=2 psick-77-%s)\n' "$sha12w" > "$STATE/parkreason-77"
printf '2\n' > "$STATE/psick-77-$sha12w"; : > "$STATE/fixbail-77-$sha_red"
out="$(run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "(w8a) human park stands despite fresh fixbail"
eq "$(cat "$STATE/parked-77" 2>/dev/null)" "$sha_red" "(w8a) human parked-77 untouched"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w8a) human park does not decrement psick"
[ -f "$STATE/fixbail-77-$sha_red" ] && ok "(w8a) fixbail left intact under human park" || bad "(w8a) fixbail consumed"
eq "$(spawns)" "0" "(w8a) nothing spawned under human park"

# (w8b) unattributed park (no parkorigin-77) stands fail-closed
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\n' "$sha_red" > "$STATE/parked-77"
printf 'legacy freeze\n' > "$STATE/parkreason-77"
printf '2\n' > "$STATE/psick-77-$sha12w"; : > "$STATE/fixbail-77-$sha_red"
out="$(run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "(w8b) unattributed park stands fail-closed"
[ -f "$STATE/parked-77" ] && ok "(w8b) unattributed parked-77 untouched" || bad "(w8b) unattributed park lifted"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w8b) unattributed park does not decrement psick"
eq "$(spawns)" "0" "(w8b) nothing spawned under unattributed park"

# (w8c) unrelated harness park (CONFLICTING) stands even with fresh fixgate
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\n' "$sha_red" > "$STATE/parked-77"
printf '%s %s\n' "$sha_red" "harness" > "$STATE/parkorigin-77"
printf 'still CONFLICTING after 3 rebases\n' > "$STATE/parkreason-77"
printf '2\n' > "$STATE/psick-77-$sha12w"; : > "$STATE/fixgate-77-$sha_red"
out="$(run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "(w8c) unrelated CONFLICTING harness park stands"
[ -f "$STATE/parked-77" ] && ok "(w8c) CONFLICTING parked-77 untouched" || bad "(w8c) CONFLICTING park lifted"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w8c) CONFLICTING park does not decrement psick"
[ -f "$STATE/fixgate-77-$sha_red" ] && ok "(w8c) fixgate left intact" || bad "(w8c) fixgate consumed"
eq "$(spawns)" "0" "(w8c) nothing spawned under CONFLICTING park"

# (w8d) BOUND 2 REVIEW-CEILING harness park stands even with fresh fixgate
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
printf '%s\n' "$sha_red" > "$STATE/parked-77"
printf '%s %s\n' "$sha_red" "harness" > "$STATE/parkorigin-77"
printf 'this PR has spent its review-round ceiling (rounds=10 MAX_REVIEW=10) at head=%s\n' "$sha_red" > "$STATE/parkreason-77"
printf '2\n' > "$STATE/psick-77-$sha12w"; : > "$STATE/fixgate-77-$sha_red"
out="$(run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "(w8d) REVIEW-CEILING harness park stands"
[ -f "$STATE/parked-77" ] && ok "(w8d) REVIEW-CEILING parked-77 untouched" || bad "(w8d) REVIEW-CEILING park lifted"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w8d) REVIEW-CEILING park does not decrement psick"
eq "$(spawns)" "0" "(w8d) nothing spawned under REVIEW-CEILING park"

# (w8e) dry-run on CI-red harness park + fixbail stays read-only; then live fixgate lifts & dispatches
reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
run_pass >/dev/null; run_pass >/dev/null; run_pass >/dev/null
: > "$STATE/fixbail-77-$sha_red"
out="$(PS_DRY_RUN=1 run_pass)"
has "$out" "skip #77: parked at this head — needs a human" "(w8e) dry-run on CI-red harness park + fixbail does not lift"
[ -f "$STATE/parked-77" ] && ok "(w8e) dry-run keeps parked-77" || bad "(w8e) dry-run lifted parked-77"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w8e) dry-run keeps psick at 2"
[ -f "$STATE/fixbail-77-$sha_red" ] && ok "(w8e) dry-run keeps fixbail" || bad "(w8e) dry-run touched fixbail"
eq "$(spawns)" "2" "(w8e) dry-run spawned nothing extra"

rm -f "$STATE/fixbail-77-$sha_red"
: > "$STATE/fixgate-77-$sha_red"
out="$(run_pass)"
has "$out" "fixgate-77-$sha_red at head=$sha12w was not an attempt" "(w8f) fixgate refunds under CI-red harness park"
has "$out" "harness park at head=$sha12w lifted after attempt refund" "(w8f) harness park lifted after refund"
has "$out" "RED #77 github-actions/docs-lint -> dispatch fix-77" "(w8f) fixer re-dispatched after refund lift"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkreason-77" ] && [ ! -e "$STATE/parkorigin-77" ] \
  && ok "(w8f) all three park files lifted cleanly" || bad "(w8f) leftover park files after refund lift"
[ ! -e "$STATE/fixgate-77-$sha_red" ] && ok "(w8f) fixgate marker consumed" || bad "(w8f) fixgate marker survived"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "(w8f) counter refunded 2->1 and re-booked to 2"
eq "$(spawns)" "3" "(w8f) 3rd spawn recorded after lift"

# (w9) direct ps_park_head input guards reject empty/whitespace sha, empty reason, non-numeric pr
reset_all
( . "$MOD"; PS_STATE_DIR="$STATE"; ps_park_head 77 "" "reason" ) 2>/dev/null; eq "$?" "1" "(w9a) empty sha refused"
( . "$MOD"; PS_STATE_DIR="$STATE"; ps_park_head 77 "aaaa bbbb" "reason" ) 2>/dev/null; eq "$?" "1" "(w9b) whitespace sha refused"
( . "$MOD"; PS_STATE_DIR="$STATE"; ps_park_head 77 "$sha_red" "" ) 2>/dev/null; eq "$?" "1" "(w9c) empty reason refused"
( . "$MOD"; PS_STATE_DIR="$STATE"; ps_park_head abc "$sha_red" "reason" ) 2>/dev/null; eq "$?" "1" "(w9d) non-numeric pr refused"
[ ! -e "$STATE/parked-77" ] && [ ! -e "$STATE/parkorigin-77" ] && [ ! -e "$STATE/parkreason-77" ] \
  && [ ! -e "$STATE/parked-abc" ] \
  && ok "(w9e) rejected ps_park_head calls write zero park files" || bad "(w9e) invalid ps_park_head call wrote files"

# (w10) psick_refund_head rejects missing dir/pr/head with rc=1 without mutating valid OR degenerate keys (#4758)
reset_all
printf '2\n' > "$STATE/psick-77-$sha12w"; : > "$STATE/fixgate-77-$sha_red"
printf '2\n' > "$STATE/psick--$sha12w";   : > "$STATE/fixgate--$sha_red"
printf '2\n' > "$STATE/psick-77-";         : > "$STATE/fixgate-77-"
_w10_ck() { # _w10_ck <label> <call-kind>
  local _lbl="$1" _kind="$2" _out _rc
  case "$_kind" in
    nodir)  _out="$( ( . "$MOD"; psick_refund_head "" 77 "$sha_red" ) 2>&1 )"; _rc=$? ;;
    nopr)   _out="$( ( . "$MOD"; psick_refund_head "$STATE" "" "$sha_red" ) 2>&1 )"; _rc=$? ;;
    nohead) _out="$( ( . "$MOD"; psick_refund_head "$STATE" 77 "" ) 2>&1 )"; _rc=$? ;;
    noargs) _out="$( ( . "$MOD"; psick_refund_head ) 2>&1 )"; _rc=$? ;;
  esac
  eq "$_rc" "1" "$_lbl returns rc=1"
  [ -z "$_out" ] && ok "$_lbl emits zero stdout/stderr" || bad "$_lbl emitted unexpected output: [$_out]"
  eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "2" "$_lbl preserves valid psick"
  eq "$(cat "$STATE/psick--$sha12w" 2>/dev/null)" "2" "$_lbl preserves empty-pr psick"
  eq "$(cat "$STATE/psick-77-" 2>/dev/null)" "2" "$_lbl preserves empty-head psick"
  [ -f "$STATE/fixgate-77-$sha_red" ] && [ -f "$STATE/fixgate--$sha_red" ] && [ -f "$STATE/fixgate-77-" ] \
    && ok "$_lbl preserves valid and degenerate fixgate markers" \
    || bad "$_lbl mutated a fixgate marker"
}
_w10_ck "(w10a) empty dir" nodir
_w10_ck "(w10b) empty pr" nopr
_w10_ck "(w10c) empty head" nohead
_w10_ck "(w10d) zero args" noargs
_w10_pos="$( ( . "$MOD"; psick_refund_head "$STATE" 77 "$sha_red" ) 2>&1 )"; _w10_prc=$?
eq "$_w10_prc" "0" "(w10e) positive control valid 3-arg refund returns rc=0"
eq "$(cat "$STATE/psick-77-$sha12w" 2>/dev/null)" "1" "(w10e) positive control decrements valid psick 2->1"
[ ! -e "$STATE/fixgate-77-$sha_red" ] \
  && ok "(w10e) positive control consumes valid fixgate marker" \
  || bad "(w10e) positive control left fixgate marker"
eq "$(cat "$STATE/psick--$sha12w" 2>/dev/null)" "2" "(w10e) positive control leaves empty-pr psick untouched"
eq "$(cat "$STATE/psick-77-" 2>/dev/null)" "2" "(w10e) positive control leaves empty-head psick untouched"

reset_all

echo "══ per-test non-vacuity: each behaviour has a targeted mutation that reddens it"
# (a) the RED arm turned into a skip ⇒ no work item, no brief
m="$(mut noRed 'RED*) ;;' 'RED*) printf "skip #%s: green\n" "$pr"; return 1 ;;')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
  out="$(run_pass "$m")"
  grep -q ' -> dispatch' <<<"$out" && bad "(a) still dispatches with the RED arm mutated — vacuous" \
    || ok "(a) FAILS when the RED arm is removed (no work item emitted)"
else bad "could not build the (a) mutant"; fi
# (b) the holder gate removed ⇒ a second spawn while the fixer is alive
m="$(mut noHold 'if [ "$hrc" -eq 0 ] || [ "$hrc" -eq 2 ]; then' 'if false; then')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"; run_pass >/dev/null; touch "$FLAGS/alive-fix-77"
  out="$(run_pass "$m")"
  [ "$(spawns)" -gt 1 ] && ok "(b) FAILS when the holder gate is removed (a second fixer is spawned)" \
    || bad "(b) still holds with the holder gate mutated — vacuous"
else bad "could not build the (b) mutant"; fi
# (v) THE REVIEW-REJECTION SOURCE'S FOUR DECISIONS, each mutated in turn (#4011). A suite that only
# asserts the happy path would pass on a module whose arm dispatches EVERY verdict, ignores the head,
# or never stops — the three ways this arm can be wrong.
m="$(mut noRevArm 'rec="$(ps_record_for "$repo" "$pr")" || return 2' 'return 2')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 3
  out="$(run_pass "$m")"
  no "$out" "REJECTED #77" "(v1) FAILS when the review arm is removed (the verdict reaches nobody — the #4011 defect)"
else bad "could not build the (v1) mutant"; fi
m="$(mut anyVerdict '    *) return 2 ;;' '    *) : ;;')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" clean 0
  out="$(run_pass "$m")"
  [ "$(spawns)" -gt 0 ] && ok "(v2) FAILS when any verdict counts as negative (a CLEAN review would spend a fixer)" \
    || bad "(v2) still holds with the verdict filter mutated — vacuous"
else bad "could not build the (v2) mutant"; fi
m="$(mut noHead '  [ "${rhead:-}" = "$sha" ] || return 2' '  :')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; rec_write 77 9999aaaa not-clean 2
  out="$(run_pass "$m")"
  [ "$(spawns)" -gt 0 ] && ok "(v3) FAILS when the head binding is dropped (a STALE verdict dispatches a fixer at a new head)" \
    || bad "(v3) still holds with the head binding mutated — vacuous"
else bad "could not build the (v3) mutant"; fi
m="$(mut capGt '[ "${1:-0}" -ge "$(ps_maxtries "$PS_MAX_TRIES")" ]' '[ "${1:-0}" -gt "$(ps_maxtries "$PS_MAX_TRIES")" ]')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
  run_pass "$m" >/dev/null; run_pass "$m" >/dev/null; run_pass "$m" >/dev/null
  [ "$(spawns)" -gt 2 ] && ok "(v4) FAILS when the per-head cap is off-by-one (a fixer that cannot fix is re-spawned for ever)" \
    || bad "(v4) still holds with the cap mutated — vacuous"
else bad "could not build the (v4) mutant"; fi

# (w1)/(w5a) NON-VACUITY PROBES (#4754): disabling CI-red parking or its dry-run guard breaks (w1)/(w5a)
cat > "$TMP/old-cipark" <<'OLD'
    if ! ps_park_head "$pr" "$sha" "CI still red ($group) at head=$sha after $bcnt fixer attempt(s) (PS_MAX_TRIES=$maxtries) — a human must decide. This budget is keyed on the TREE, so a push re-arms it; to re-arm deliberately: rm -f '$_psd/psick-$pr-$(printf '%s' "$sha" | cut -c1-12)' '$_psd/parked-$pr' '$_psd/parkreason-$pr' '$_psd/parkorigin-$pr'"; then
OLD
old_cipark="$(cat "$TMP/old-cipark")"
m="$(mut noCiPark "$old_cipark" "    if false; then")" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  if ! bash -n "$m" 2>/dev/null; then
    bad "(w1) noCiPark mutant failed bash -n"
  else
    reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
    printf '2\n' > "$STATE/psick-77-$sha12w"
    run_pass "$m" >/dev/null
    [ -f "$STATE/parked-77" ] && bad "(w1) still writes parked-77 with ps_park_head mutated — vacuous" \
      || ok "(w1) FAILS when CI-red ps_park_head is mutated (no parked-77 written)"
  fi
else bad "could not build the (w1) noCiPark mutant"; fi

cat > "$TMP/old-cidry" <<'OLD'
    if [ "${PS_DRY_RUN:-0}" = "1" ]; then
      printf 'RED #%s %s -> would-park at the cap (dry-run: no park written)\n' "$pr" "$group"
      return 1
    fi
OLD
old_cidry="$(cat "$TMP/old-cidry")"
m="$(mut noCiDryRun "$old_cidry" "    :")" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  if ! bash -n "$m" 2>/dev/null; then
    bad "(w5a) noCiDryRun mutant failed bash -n"
  else
    reset_all; pulls_one 77 "$sha_red"; red_surface "$sha_red"
    printf '2\n' > "$STATE/psick-77-$sha12w"
    PS_DRY_RUN=1 run_pass "$m" >/dev/null
    [ -f "$STATE/parked-77" ] && ok "(w5a) FAILS when CI-red PS_DRY_RUN guard is removed (dry-run wrongly writes parked-77)" \
      || bad "(w5a) still skips writing parked-77 with PS_DRY_RUN guard removed — vacuous"
  fi
else bad "could not build the (w5a) noCiDryRun mutant"; fi

# (w6c)/(w10) NON-VACUITY PROBES (#4758): removing review-fix PS_MAX_TRIES=0 guard or psick_refund_head arg guard fails loudly
cat > "$TMP/old-revzero" <<'OLD'
  maxtries="$(ps_maxtries "${PS_MAX_TRIES:-}")"
  if [ "$maxtries" -eq 0 ]; then
    printf 'skip #%s: pr-sickness review-fix budget disabled (PS_MAX_TRIES=0 — nothing spawned, nothing parked)\n' "$pr"
    return 1
  fi
OLD
old_revzero="$(cat "$TMP/old-revzero")"
m="$(mut noRevZeroGuard "$old_revzero" "  :")" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  if ! bash -n "$m" 2>/dev/null; then
    bad "(w6c) noRevZeroGuard mutant failed bash -n"
  else
    reset_all; pulls_one 77 "$sha_red"; rec_write 77 "$sha_red" not-clean 2
    PS_MAX_TRIES=0 run_pass "$m" >/dev/null
    [ -f "$STATE/parked-77" ] && [ -s "$FIX/comment-posts.log" ] \
      && ok "(w6c) FAILS when review-fix PS_MAX_TRIES=0 guard is removed (escalates and parks at 0)" \
      || bad "(w6c) still skips under PS_MAX_TRIES=0 with guard removed — vacuous"
  fi
else bad "could not build the (w6c) noRevZeroGuard mutant"; fi

m="$(mut noRefundArgGuard '  [ -n "$dir" ] && [ -n "$pr" ] && [ -n "$head" ] || return 1' '  :')" 2>/dev/null || m=""
if [ -n "$m" ] && [ -f "$m" ]; then
  if ! bash -n "$m" 2>/dev/null; then
    bad "(w10) noRefundArgGuard mutant failed bash -n"
  else
    reset_all
    printf '2\n' > "$STATE/psick--$sha12w"; : > "$STATE/fixgate--$sha_red"
    printf '2\n' > "$STATE/psick-77-";       : > "$STATE/fixgate-77-"
    ( . "$m"; psick_refund_head "$STATE" "" "$sha_red" ) >/dev/null 2>&1; _mr1=$?
    ( . "$m"; psick_refund_head "$STATE" 77 "" ) >/dev/null 2>&1; _mr2=$?
    [ "$_mr1" -eq 0 ] && [ "$_mr2" -eq 0 ] \
      && [ "$(cat "$STATE/psick--$sha12w" 2>/dev/null)" = "1" ] \
      && [ "$(cat "$STATE/psick-77-" 2>/dev/null)" = "1" ] \
      && ok "(w10) FAILS when psick_refund_head arg guard is removed (mutates degenerate keys)" \
      || bad "(w10) degenerate keys stayed untouched with arg guard removed (rc1=$_mr1 rc2=$_mr2)"
  fi
else bad "could not build the (w10) noRefundArgGuard mutant"; fi

# ⛔ (e)'s MUTATION IS THE SECTION-(f) ARM ABOVE (f9b-f12), NOT A SEPARATE sed. Its target used to be
# `if [ "$q" -gt "$c" ]` inside the queue predicate, which no longer exists in this module; the
# mutation now RESTORES that old predicate (ceiling from the in-progress count, applied to repair) and
# shows arm (e1) going red on it. A second, weaker "delete the gate" mutant here would restate the
# same fact and could not even be built.


echo
echo "══ RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "NO ISSUES FOUND"
