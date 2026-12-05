#!/usr/bin/env bash
# exec-scope.test.sh — the suite for the prevention primitive (agent-infra#1142).
#
# ⛔ WHAT THIS SUITE MUST PROVE, AND WHY EACH ARM EXISTS. The measured defect is not "the reaper missed
# one process": three children of `tests/review-pr/run.sh` runners were alive SIXTEEN DAYS, at ~1.5
# cores, and they RESPAWNED whenever a child was killed because the parent loop survived. Prevention is
# load-bearing because detection cannot see that: on macOS there is no subreaper and no cgroup, so a
# scan recognises an orphan only by its symptoms, and a process that keeps a live cwd, a plausible argv
# and a quiet CPU looks exactly like work. So the arms below are about the SCOPE, not about detection:
#
#   1  a child that backgrounds a spinner and exits 0 leaves NOTHING behind (the leak shape)
#   2  the wrapper returns the child's own status, so adopting it cannot change a suite's verdict
#   2b a child that could not be STARTED is 124 on both scoped arms, never 0 (a wrapper that ran
#      nothing must not report success)
#   3  the wrapper PRINTS the reading (mechanism, pid, pgid/cgroup) and the teardown's outcome
#   4  `--sweep-group` refuses the three ids that would make it a self-kill or a whole-box kill
#      (0 = the caller's own group, 1 = "every process I may signal", non-numeric)
#   5  `--sweep-group` collects a genuinely live group started by someone else
#   6  the cgroup arm writes `cgroup.kill` (the only primitive that survives `setsid`) and says so
#   7  requiring the cgroup arm on a host without it is a REFUSAL, never a silent degrade
#   8  a leaked-and-UNCOLLECTABLE scope is reported as a failure, not a clean exit
#
# ⛔ THE cgroup ARM IS DRIVEN THROUGH AN EMULATION SEAM, AND THAT IS STATED RATHER THAN DRESSED UP. macOS
# has no cgroup v2 at all, and CI cannot assume a delegated subtree on Linux, so `EXEC_SCOPE_CGROUP_EMULATE=1`
# creates only the three control files the tool reads or writes. What that proves is the tool's own FILE
# PROTOCOL (it moves the child in, and it writes the kill), never a kernel behaviour. A real delegation
# is the only thing that proves the kill itself — and the docs say so rather than claiming this suite
# closes it.
#
# Runtime: a few seconds. Every wait is bounded, and no arm sleeps longer than its own grace.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCOPE="$HERE/exec-scope.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/exec-scope.XXXXXX")" || exit 2
trap 'rm -rf "$T"' EXIT

fails=0
ck() { if [ "$1" -eq 0 ]; then printf 'PASS %s\n' "$2"; else printf 'FAIL %s\n' "$2"; fails=$((fails + 1)); fi; }
ck_eq() { if [ "$1" = "$2" ]; then printf 'PASS %s\n' "$3"; else printf 'FAIL %s (wanted %s, got %s)\n' "$3" "$1" "$2"; fails=$((fails + 1)); fi; }

has() { # has <text> <needle> -> 0 when the needle occurs literally in the text
    # ⛔ NOT `printf … | grep -q`: a `grep -q` that exits on the first match closes the pipe under the
    # writer, and this repo bans that shape (scripts/check-no-sigpipe-grep.sh). The test is a substring
    # check, so `case` says it directly — no fork, no pipe, nothing to get SIGPIPE.
    case "$1" in
        *"$2"*) return 0 ;;
    esac
    return 1
}

TAG="execscopetest$$"
live_tag() { ps -A -o args= -ww 2>/dev/null | grep -c -- "$TAG" || true; }

printf '── arm 1: the leak shape (child backgrounds a spinner, then exits 0) ──\n'
cat > "$T/leaky.sh" <<EOF
#!/usr/bin/env bash
# Background a spinner running under the tag, then exit 0 — the #1142 shape in miniature.
( while :; do :; done ) &
echo "\$!" > "$T/spinner.pid"
exit 0
EOF
EXEC_SCOPE_GRACE=1 EXEC_SCOPE_QUIET=1 bash "$SCOPE" -- bash "$T/leaky.sh" >"$T/out1" 2>&1
rc1=$?
ck_eq 0 "$rc1" "the wrapper returns the child's own status (0)"
spid="$(cat "$T/spinner.pid" 2>/dev/null || echo)"
if [ -n "$spid" ]; then
    if kill -0 "$spid" 2>/dev/null; then
        printf 'FAIL the backgrounded spinner (pid %s) SURVIVED the scope\n' "$spid"; fails=$((fails + 1))
    else
        printf 'PASS the backgrounded spinner is gone — the group was collected, not just the child\n'
    fi
else
    printf 'FAIL the fixture did not record a spinner pid — arm is vacuous\n'; fails=$((fails + 1))
fi

printf '\n── arm 2: status propagation, and stdout inherits ──\n'
out="$(EXEC_SCOPE_QUIET=1 bash "$SCOPE" -- bash -c 'echo HELLO; exit 7' 2>/dev/null)"; rc=$?
ck_eq 7 "$rc" "a child that exits 7 exits the wrapper 7 (adopting it cannot change a verdict)"
ck "$(has "$out" 'HELLO' && echo 0 || echo 1)" "the child's stdout is inherited, not swallowed"

printf '\n── arm 2b: a child that could NOT BE STARTED is 124, on BOTH scoped arms ──\n'
# ⛔ THE FALSE PASS THE REVIEW FOUND (#4307 finding 2). A mistyped path / missing interpreter /
# unexecutable target is not a status to propagate: there is nothing to propagate, so `perl -e …
# exec @ARGV` used to fall off the end of `-e` and return PERL'S 0. The wrapper exited 0 having
# started nothing, so a suite adopted onto it went green having executed nothing. The contract in the
# header says 124, and it now exists in both launchers rather than only in the comment.
EXEC_SCOPE_MECHANISM=pgroup EXEC_SCOPE_GRACE=1 EXEC_SCOPE_QUIET=1 \
    bash "$SCOPE" -- /nonexistent-cmd-xyz >/dev/null 2>&1; rc=$?
ck_eq 124 "$rc" "process-group arm: a command that cannot start => 124 (NOT perl's 0)"
CG0="$T/cgroot0"; mkdir -p "$CG0/eldato-scopes" && : > "$CG0/cgroup.controllers"
EXEC_SCOPE_CGROUP_EMULATE=1 EXEC_SCOPE_CGROUP_ROOT="$CG0" EXEC_SCOPE_MECHANISM=cgroup \
    EXEC_SCOPE_GRACE=1 EXEC_SCOPE_QUIET=1 bash "$SCOPE" -- /nonexistent-cmd-xyz >/dev/null 2>&1; rc=$?
ck_eq 124 "$rc" "cgroup arm: the same event => the SAME 124 (the arms must not disagree)"
# A child that exits 124 BY ITSELF is still the child's own status — 124 is not a magic wrapper
# value that swallows a real verdict. Stated because the two are indistinguishable by number alone.
out="$(EXEC_SCOPE_QUIET=1 bash "$SCOPE" -- bash -c 'exit 124' 2>/dev/null)"; rc=$?
ck_eq 124 "$rc" "a child that exits 124 itself still reports 124 (status is propagated, not invented)"

printf '\n── arm 3: the reading ──\n'
out="$(EXEC_SCOPE_MECHANISM=pgroup EXEC_SCOPE_GRACE=1 bash "$SCOPE" -- /bin/true 2>&1)"
ck "$(has "$out" 'EXEC-SCOPE mechanism=pgroup' && echo 0 || echo 1)" \
   "it prints the MECHANISM it selected"
ck "$(has "$out" 'EXEC-SCOPE child=' && has "$out" ' pgid=' && echo 0 || echo 1)" \
   "it prints the child pid AND the pgid it will signal"
ck "$(has "$out" 'EXEC-SCOPE sweep pgid=' && echo 0 || echo 1)" \
   "it prints the sweep's own reading (pgid, member count, liveness)"
ck "$(has "$out" '✅' && echo 0 || echo 1)" \
   "it prints the teardown VERDICT, not just the action"

printf '\n── arm 4: --sweep-group refuses the ids that would be a catastrophe ──\n'
EXEC_SCOPE_QUIET=1 bash "$SCOPE" --sweep-group 0 >/dev/null 2>"$T/e4a"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "pgid 0 is REFUSED (it is the caller's own group)"
ck "$(grep -q 'refusing pgid 0' "$T/e4a" && echo 0 || echo 1)" "…and says why"
own="$(ps -o pgid= -p $$ | tr -d ' ')"
EXEC_SCOPE_QUIET=1 bash "$SCOPE" --sweep-group "$own" >/dev/null 2>"$T/e4b"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "THIS process's own pgid is REFUSED (a sweep would signal the driver)"
EXEC_SCOPE_QUIET=1 bash "$SCOPE" --sweep-group notanumber >/dev/null 2>&1; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "a non-numeric pgid is REFUSED"
# ⛔ `1` IS NOT A GROUP — IT IS "EVERY PROCESS THIS USER MAY SIGNAL" (#4307 round 2). The kernel reads
# `kill(-1, sig)` as the POSIX all-processes case, so one CLI argument would TERM→KILL the harness,
# every lane, every session and the caller's own shell. It looked safe because `ps -o pgid= -p 1` IS 1,
# so the tool's own `members=1 … member 1 1 /sbin/init` reading endorsed the id.
EXEC_SCOPE_QUIET=1 bash "$SCOPE" --sweep-group 1 >/dev/null 2>"$T/e4c"; rc=$?
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" "pgid 1 is REFUSED ('kill -- -1' would signal the whole box)"
ck "$(grep -q 'refusing pgid 1' "$T/e4c" && echo 0 || echo 1)" "…and says why"

printf '\n── arm 5: --sweep-group collects a live group started elsewhere ──\n'
# A real group leader, started the way a runner starts a shard: setpgrp, then a background spinner.
perl -e 'setpgrp(0,0); exec @ARGV' -- bash -c 'while :; do :; done' "$TAG-sweep" >/dev/null 2>&1 &
gpid=$!
sleep 0.3
if kill -0 -- "-$gpid" 2>/dev/null; then
    printf 'PASS the fixture group %s is live before the sweep (the arm is not vacuous)\n' "$gpid"
else
    printf 'FAIL the fixture group never came up — arm 5 is vacuous\n'; fails=$((fails + 1))
fi
EXEC_SCOPE_GRACE=1 bash "$SCOPE" --sweep-group "$gpid" >"$T/out5" 2>&1; rc=$?
ck_eq 0 "$rc" "--sweep-group exits 0 when the group is collected"
ck "$(kill -0 -- "-$gpid" 2>/dev/null && echo 1 || echo 0)" "…and the group is actually gone"
ck "$(grep -q 'members=' "$T/out5" && echo 0 || echo 1)" "…and it printed the member count it read"

printf '\n── arm 6: the cgroup arm (EMULATED — see the header) ──\n'
CG="$T/cgroot"; mkdir -p "$CG/eldato-scopes" && : > "$CG/cgroup.controllers"
out="$(EXEC_SCOPE_CGROUP_EMULATE=1 EXEC_SCOPE_CGROUP_ROOT="$CG" EXEC_SCOPE_MECHANISM=cgroup \
       bash "$SCOPE" -- bash -c 'echo IN; exit 3' 2>&1)"; rc=$?
ck_eq 3 "$rc" "the cgroup arm returns the child's status"
ck "$(has "$out" 'mechanism=cgroup' && echo 0 || echo 1)" "it SELECTED the cgroup arm"
ck "$(has "$out" 'wrapper stays OUTSIDE the kill subtree' && echo 0 || echo 1)" \
   "the wrapper puts the CHILD in the cgroup, not itself (a self-kill could not report or return)"
ck "$(has "$out" 'primitive=cgroup.kill' && echo 0 || echo 1)" \
   "it used cgroup.kill — the primitive that survives setsid — and SAID so"
ck "$(has "$out" '✅ cgroup' && echo 0 || echo 1)" "it reports the cgroup collected"
ck "$([ -z "$(ls -A "$CG/eldato-scopes" 2>/dev/null)" ] && echo 0 || echo 1)" \
   "no scope directory is left behind"

printf '\n── arm 7: requiring the cgroup arm where there is none is a REFUSAL ──\n'
EMPTY="$T/nocgroup"; mkdir -p "$EMPTY"
EXEC_SCOPE_CGROUP_ROOT="$EMPTY" EXEC_SCOPE_MECHANISM=cgroup bash "$SCOPE" -- /bin/true >/dev/null 2>"$T/e7"; rc=$?
ck_eq 2 "$rc" "EXEC_SCOPE_MECHANISM=cgroup without cgroup v2 => exit 2"
ck "$(grep -q 'not a cgroup v2 hierarchy' "$T/e7" && echo 0 || echo 1)" "…and says what it could not find"
out="$(EXEC_SCOPE_CGROUP_ROOT="$EMPTY" EXEC_SCOPE_MECHANISM=auto bash "$SCOPE" -- /bin/true 2>&1)"; rc=$?
ck_eq 0 "$rc" '…while `auto` still runs, and'
ck "$(has "$out" 'mechanism=pgroup' && echo 0 || echo 1)" \
   "…declares which arm it actually used rather than implying the complete one"

printf '\n── arm 8: a scope that cannot be made empty is a FAILURE ──\n'
# Emulated cgroup whose `events` file claims it is still populated after the kill: the teardown must
# refuse to call that clean, and the run's status must not stay 0.
CG2="$T/cgroot2"; mkdir -p "$CG2/eldato-scopes" && : > "$CG2/cgroup.controllers"
cat > "$T/populate.sh" <<EOF
#!/usr/bin/env bash
# Simulate a real cgroupfs that still reports populated=1 after cgroup.kill.
for d in "$CG2"/eldato-scopes/*/; do printf 'populated 1\n' > "\$d/cgroup.events" 2>/dev/null; done
EOF
chmod +x "$T/populate.sh"
# The seam is a real cgroupfs file write, so the fixture plants it *after* the scope exists: the child
# itself does the planting before it exits.
out="$(EXEC_SCOPE_CGROUP_EMULATE=1 EXEC_SCOPE_CGROUP_ROOT="$CG2" EXEC_SCOPE_MECHANISM=cgroup \
       bash "$SCOPE" -- bash -c "sleep 0.2; bash '$T/populate.sh'; exit 0" 2>&1)"; rc=$?
ck "$(has "$out" '❌ LEAK' && echo 0 || echo 1)" \
   "a cgroup still populated after the teardown is reported as a LEAK"
ck "$([ "$rc" -ne 0 ] && echo 0 || echo 1)" \
   "…and the run's status is not 0 (a clean exit over a live scope is the false PASS)"

printf '\n── mutations: each mechanism must be load-bearing ──\n'
# ⛔ THE ASSERTION IS "THE LEAK COMES BACK WHEN THE MECHANISM IS REMOVED". Each mutation copies the
# shipped script, removes ONE thing, and the arm that depends on it must flip. A mutation that leaves
# the arm green prints FAIL — a prevention primitive whose removal is invisible is not a primitive.
mut_flip() { # mut_flip <name> <sed-expr> <runner-fn> <label>
    # ⛔ SEPARATE `local` STATEMENTS: bash 3.2 (the /bin/bash on macOS) resolves `m="$T/mut-$name.sh"`
    # inside ONE `local` against the OUTER `name`, which is unset under `set -u` — so the whole suite
    # died with "name: unbound variable" on the exact platform it most needs to run on.
    local name="$1"
    local expr="$2"
    local runner="$3"
    local label="$4"
    local m
    m="$T/mut-$name.sh"
    sed "$expr" "$SCOPE" > "$m"
    if cmp -s "$SCOPE" "$m"; then
        printf 'FAIL %s (mutation did not change the file — the sed no longer matches)\n' "$label"
        fails=$((fails + 1)); return
    fi
    # ⛔ POLARITY: the runner returns 0 when the MUTATION WAS CAUGHT (the leak came back / the reading
    # says the wrong primitive). Returning 0 therefore means PASS. The first draft had these two
    # branches the other way round and reported "not load-bearing" for two mutations that were in fact
    # caught — a mutation table with inverted polarity is worse than none, because it certifies the
    # opposite of what it measured.
    if "$runner" "$m"; then
        printf 'PASS %s (the arm goes red)\n' "$label"
    else
        printf 'FAIL %s (the arm still passes — the mechanism is not load-bearing)\n' "$label"
        fails=$((fails + 1))
    fi
}


# runner: the leak arm, driven through a MUTATED copy. Returns non-zero when the mutation is detected,
# i.e. when the spinner SURVIVES.
leak_arm() { # leak_arm <script> -> 0 when the mutation was CAUGHT (leak came back)
    local s="$1" sp
    rm -f "$T/spinner.pid"
    EXEC_SCOPE_GRACE=1 EXEC_SCOPE_QUIET=1 bash "$s" -- bash "$T/leaky.sh" >/dev/null 2>&1
    sp="$(cat "$T/spinner.pid" 2>/dev/null || echo)"
    [ -n "$sp" ] || return 1               # no fixture => cannot decide => treat as NOT caught
    if kill -0 "$sp" 2>/dev/null; then
        kill -9 "$sp" 2>/dev/null          # clean up after ourselves either way
        return 0
    fi
    return 1
}

mut_flip teardown 's/^    case "\$SCOPE_KIND" in$/    return 0  # mutated: teardown does nothing\n    case "$SCOPE_KIND" in/' \
    leak_arm "drop the teardown body => the backgrounded spinner survives"
# ⛔ BOTH SIGNALS, NOT JUST THE TERM. `sweep_group` escalates TERM→KILL, so a mutation that pid-ifies
# only the TERM is still caught by the group KILL and the arm stays green — the first draft of this
# line did exactly that and the mutation table correctly called it out. The anti-pattern being tested
# is "signal the pid, not the scope", so both stages must be pid-only for the mutation to mean anything.
mut_flip pidsig 's/kill -TERM -- "-\$g"/kill -TERM "$g"/; s/kill -KILL -- "-\$g"/kill -KILL "$g"/' \
    leak_arm "signal the pid instead of the group (both stages) => the spinner survives"

# runner for the cgroup mutation: assert the printed primitive, not an rc.
prim_arm() { # prim_arm <script> -> 0 when the mutation was CAUGHT
    local s="$1" out
    rm -rf "$CG/eldato-scopes"; mkdir -p "$CG/eldato-scopes"
    out="$(EXEC_SCOPE_CGROUP_EMULATE=1 EXEC_SCOPE_CGROUP_ROOT="$CG" EXEC_SCOPE_MECHANISM=cgroup \
           bash "$s" -- /bin/true 2>&1)"
    case "$out" in *primitive=cgroup.kill*) return 1 ;; esac
    return 0
}
mut_flip cgkill 's/^    if \[ -w "\$cg\/cgroup.kill" \]; then$/    if false; then # mutated: never use cgroup.kill/' \
    prim_arm "never use cgroup.kill => the arm falls back and the reading says so (the mutation is caught)"

# runner: a command that cannot be started. Returns 0 when the mutation was CAUGHT, i.e. when the
# wrapper reports SUCCESS for a child it never ran.
start_arm() { # start_arm <script> -> 0 when the mutation was CAUGHT
    local s="$1" rc
    EXEC_SCOPE_MECHANISM=pgroup EXEC_SCOPE_GRACE=1 EXEC_SCOPE_QUIET=1 \
        bash "$s" -- /nonexistent-cmd-xyz >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    return 1
}
mut_flip launch 's/setpgrp(0,0); exec @ARGV; exit 124/setpgrp(0,0); exec @ARGV/' \
    start_arm "delete the launcher's \`exit 124\` => a wrapper that started NOTHING exits 0 (the false PASS)"

# ⛔ AND THE CGROUP LAUNCHER'S OWN COPY OF THE SAME GUARD (#4307 round 2). The arms disagreeing on a
# status is how finding 2 happened in the first place, so the attribution has to cover BOTH — the
# mutation row named only the pgroup launcher.
CGX="$T/cgroot-x"; mkdir -p "$CGX/eldato-scopes" && : > "$CGX/cgroup.controllers"
start_arm_cg() { # start_arm_cg <script> -> 0 when the mutation was CAUGHT
    local s="$1" rc
    EXEC_SCOPE_CGROUP_EMULATE=1 EXEC_SCOPE_CGROUP_ROOT="$CGX" EXEC_SCOPE_MECHANISM=cgroup \
        EXEC_SCOPE_GRACE=1 EXEC_SCOPE_QUIET=1 bash "$s" -- /nonexistent-cmd-xyz >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    return 1
}
mut_flip cgex 's/^        exit 124;.*$/        exit 0;/' \
    start_arm_cg "delete the CGROUP launcher's \`exit 124\` => that arm reports success for an unstarted child"

printf '\n'
if [ "$fails" -ne 0 ]; then
    printf '%s assertion(s) FAILED\n' "$fails"
    exit 1
fi
printf 'all exec-scope arms PASS\n'
exit 0
