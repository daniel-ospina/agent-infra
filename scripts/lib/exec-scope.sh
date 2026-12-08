#!/usr/bin/env bash
# exec-scope.sh — run ONE invocation inside its own scope, so nothing it starts can outlive it
# (agent-infra#1142).
#
# ── THE DEFECT THIS PREVENTS ───────────────────────────────────────────────────────────────────
# Measured on this host: three children of `tests/review-pr/run.sh` runners were alive SIXTEEN DAYS at
# ~50% of a core each (~1.5 cores), inside a nested fixture tree, and they RESPAWNED whenever a child
# was killed because the parent loop was still running. Host load 379 → 81 after killing the children
# AND their drivers. The same signature as the original report (one child, 4.5 h, 135 CPU-minutes,
# cwd already deleted). Nothing owned them: re-parented, no session, no transcript.
#
# Killing the PID is not a fix. The measured literature is unambiguous: signalling a single pid leaves
# workers alive once they re-parent, and the thing that actually collects them is the *scope* — the
# process GROUP, or better the CGROUP — never the pid.
#
# ── PREVENTION, NOT DETECTION — AND WHY IT IS LOAD-BEARING ────────────────────────────────────
# Detection is a scan of `ps` for processes that look ownerless. On Linux it can be made COMPLETE
# (`PR_SET_CHILD_SUBREAPER` adopts orphaned descendants, and a cgroup can be enumerated). On macOS
# **there is no subreaper and no cgroup**, so a scan there is inherently INCOMPLETE: it can only
# recognise an orphan by its symptoms, and a process that keeps a live cwd, a plausible argv and a
# quiet CPU looks exactly like work. That is how a 16-day leak hides from every census we have.
# Prevention does not depend on recognising anything: the scope is created BEFORE the work starts and
# torn down when the invocation ends — including on abnormal exit — so the leak is structurally
# impossible rather than merely visible.
#
# ⛔ THE TWO BACKENDS ARE NOT EQUIVALENT, AND THIS FILE DOES NOT PRETEND THEY ARE:
#
#   cgroup v2 (Linux)   A delegated subtree under the cgroup root. The CHILD moves itself into it as
#                       its first act, BEFORE `exec`, so it and every descendant inherit membership —
#                       including anything that calls `setsid()`, which is precisely the property a
#                       process group lacks. Teardown writes `1` to `cgroup.kill`, which atomically
#                       SIGKILLs every member of the subtree. COMPLETE.
#                       ⛔ IT IS THE CHILD, NOT THE WRAPPER (`cgroup_enter_and_exec`, and the note
#                       there): a wrapper that moved ITSELF in could never verify emptiness, print the
#                       reading, or return the child's status, because `cgroup.kill` SIGKILLs the
#                       writer too. This paragraph said "the wrapper moves ITSELF into it" until
#                       #4307's review; a maintainer restoring THAT design would build a supervisor
#                       that kills itself on every teardown.
#
#   process group (POSIX, incl. macOS)
#                       The child is started as its own group leader (`setpgrp` before `exec`), and
#                       teardown signals the group. This collects every ordinary descendant — which is
#                       the measured leak class, because a suite's children do not call `setsid` —
#                       but IT IS ESCAPABLE: a child that creates its own session/group leaves ours,
#                       and on macOS nothing can follow it. STATED LIMIT, not a silent one.
#
# So: the cgroup arm is the complete one and is preferred automatically wherever it exists; the
# process-group arm is what macOS has, and it is the reason this tool still has value there. Neither
# replaces the census — `scripts/orphan-reap.py` remains the backstop for what these miss, with its
# own stated blind spots.
#
# ── IT PRINTS THE READING IT USED ─────────────────────────────────────────────────────────────
# A tool that acts without printing the numbers it acted on is indistinguishable from one that
# guessed. Every run prints `EXEC-SCOPE mechanism=… pid=… child=… scope=…`, and the teardown prints
# what it signalled and what survived. Nothing here is silent.
#
# ── USAGE ──────────────────────────────────────────────────────────────────────────────────────
#   bash scripts/lib/exec-scope.sh -- <cmd> [args…]     # scoped run; exits with <cmd>'s status
#   bash scripts/lib/exec-scope.sh --sweep-group <pgid> # collect an EXISTING group (see below)
#   bash scripts/lib/exec-scope.sh --explain            # print the mechanism this host selects
#
# `--sweep-group` exists because the most important caller already creates the group: a shard driver
# under `set -m` has one, and its bug was never "no group" — it was that nothing signalled the group
# when the shard finished NORMALLY (only the timeout path did). One sweep, after the child is reaped,
# closes that. It takes a pgid, refuses `0` (which is the CALLER'S OWN group — `kill -0 -- -0`
# succeeds, so `0` would be a self-kill and a permanent false leak), and refuses any pgid equal to
# this process's own group.
#
# Exit status: the child's own status; 124 if the child could not be started; 1 when the teardown ran
# and SURVIVORS were found (a leak is a failure, not a warning — the #3011 precedent: a suite that
# exits 0 while leaving live processes behind is a FALSE PASS).
#
# ⛔ 124 IS A CONTRACT BOTH SCOPED ARMS IMPLEMENT, AND IT USED TO EXIST ONLY IN THIS COMMENT (#4307
# review finding 2). The process-group arm launched `perl -e 'setpgrp(0,0); exec @ARGV'` with no
# failure branch, so a mistyped path / missing interpreter / unexecutable target fell off the end of
# `-e` and returned PERL'S status — 0. A suite adopted onto this wrapper went green having executed
# nothing, while the cgroup arm returned 4 for the same event (a third value, also undocumented).
# Both launchers now `exit 124` after a failed `exec`, so "could not start" is one number on both
# arms. The unscoped degrades (`setsid`, and the no-scope arm) return the TOOL's own status — for a
# missing command that is 127 — and that is stated rather than folded into 124, because a tool that
# legitimately exits 127 must not be indistinguishable from a wrapper that never started it.
#
# ── ENVIRONMENT (complete — anything else changes nothing) ────────────────────────────────────
#   EXEC_SCOPE_MECHANISM    auto (default) | cgroup | pgroup. `pgroup` forces the portable arm —
#                           the seam the suite uses on Linux, and the way to opt OUT of cgroup
#                           delegation on a host where it would be inappropriate.
#   EXEC_SCOPE_CGROUP_ROOT  default /sys/fs/cgroup.
#   EXEC_SCOPE_CGROUP_PARENT default <root>/eldato-scopes — the subtree this tool creates under.
#   EXEC_SCOPE_GRACE        default 5 — seconds between TERM and KILL.
#   EXEC_SCOPE_QUIET        1 suppresses the reading lines (the verdict still goes to stderr).
set -u

PROG="exec-scope"
MECH="${EXEC_SCOPE_MECHANISM:-auto}"
CGROUP_ROOT="${EXEC_SCOPE_CGROUP_ROOT:-/sys/fs/cgroup}"
CGROUP_PARENT="${EXEC_SCOPE_CGROUP_PARENT:-$CGROUP_ROOT/eldato-scopes}"
GRACE="${EXEC_SCOPE_GRACE:-5}"
QUIET="${EXEC_SCOPE_QUIET:-0}"

# Own pid/pgid, read once. `ps -o pgid=` is portable; `$$` is not the pgid when the caller ran us
# from a job-control shell, and the sweep's whole safety rests on knowing which group we are IN.
SELF_PID=$$
SELF_PGID="$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')"

# ⛔ NOT `say`. macOS ships /usr/bin/say (text-to-speech), so a helper with that name that is ever
# missing — a slice of this file run in a fresh shell, a pre-fix worktree — SPEAKS the reading aloud
# instead of logging it (#2910). `log_line` is the print helper this file defines for itself; it is a
# file-scope function here, so any fragment must stub it (scripts/lib/frag-stubs.sh's FRAG_STUBS does).
log_line() { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 2; }

# ── mechanism selection ───────────────────────────────────────────────────────────────────────
# ⛔ A CGROUP THAT CANNOT BE CREATED IS NOT A REASON TO FAIL THE WORK — but it IS a reason to say so.
# `auto` degrades to the process group with a line naming what it could not use; a caller that
# REQUIRES the complete arm passes `EXEC_SCOPE_MECHANISM=cgroup` and gets exit 2 instead, so an
# operator who believes they are on the complete arm cannot be silently downgraded.
cgroup_available() {
    # v2 marker: `cgroup.controllers` exists only on the unified hierarchy. A v1 host (`cgroup/` with
    # `memory/` etc.) is NOT silently treated as v2 — there is no `cgroup.kill` there.
    [ -f "$CGROUP_ROOT/cgroup.controllers" ] || return 1
    command -v mkdir >/dev/null 2>&1 || return 1
    return 0
}

# ⛔ THE RESULT COMES BACK IN A VARIABLE, NOT IN STDOUT. `die` exits, and an `exit` inside `$( … )`
# exits only the SUBSTITUTION SHELL — so `k="$(select_mechanism)"` turned the refusal into an empty
# `$k` and the run carried on into the process-group arm: a required-and-unavailable cgroup arm
# silently DEGRADED to the escapable one, which is the fail-open direction and exactly what
# `EXEC_SCOPE_MECHANISM=cgroup` exists to forbid. The suite's arm 7 caught it (`wanted 2, got 0`);
# it is written here rather than only in the test because the next refactor will otherwise recreate it.
SELECTED=""
select_mechanism() {
    SELECTED=""
    case "$MECH" in
        pgroup) SELECTED=pgroup ;;
        cgroup) cgroup_available || die "EXEC_SCOPE_MECHANISM=cgroup is required but $CGROUP_ROOT is not a cgroup v2 hierarchy (no cgroup.controllers)"; SELECTED=cgroup ;;
        auto)   if cgroup_available; then SELECTED=cgroup; else SELECTED=pgroup; fi ;;
        *) die "unrecognised EXEC_SCOPE_MECHANISM='$MECH' (auto|cgroup|pgroup)" ;;
    esac
}

# ── the portable group arm ───────────────────────────────────────────────────────────────────
# `kill -0 -- -<pgid>` asks about the GROUP; it succeeds while ANY member lives, including after the
# leader has exited (a group outlives its leader). That is the fact the teardown relies on.
group_alive() {
    case "${1:-}" in ''|*[!0-9]*|0) return 1 ;; esac
    kill -0 -- "-$1" 2>/dev/null
}

group_members() { # <pgid> -> "pid args" per line, READ ONLY
    # ⛔ NOT `ps -g`: on macOS `-g` selects by SECURITY group, so it would print the whole login
    # user's process table as if it were the leak (the same trap fixture-hermetic.sh records).
    ps -A -o pid=,pgid=,args= -ww 2>/dev/null | awk -v g="$1" '$2 == g'
}

sweep_group() { # <pgid> -> 0 clean, 1 survivors; ALWAYS prints the reading
    local g="${1:-}" before survived i=0 what
    case "$g" in
        ''|*[!0-9]*) warn "  $PROG: --sweep-group needs a numeric pgid, got '$g' — nothing signalled"; return 1 ;;
        0) warn "  $PROG: refusing pgid 0 — that is the CALLER'S OWN process group ('kill -0 -- -0' succeeds), so this would be a self-kill"; return 1 ;;
        # ⛔ AND `1` IS NOT A GROUP EITHER — it is POSIX's "every process I may signal". The kernel
        # does not treat `-1` as pgid 1: `kill(-1, sig)` walks the whole process table, so this tool
        # would TERM→KILL the harness, every lane, every agent session and the caller's own shell
        # from one CLI argument. It looked safe because `ps -o pgid= -p 1` IS 1 (init leads it), so
        # `group_members 1` printed a plausible member row and the reading endorsed the id. The
        # guard below is `group_alive()`'s rule in `scripts/orphan-reap.py` (`pgid <= 1` is never
        # signalled), which caught the general case and did not get carried here (#4307 round 2).
        1) warn "  $PROG: refusing pgid 1 — 'kill -- -1' signals EVERY process this user may signal, not the group init leads"; return 1 ;;
    esac
    if [ "$g" = "${SELF_PGID:-}" ]; then
        warn "  $PROG: refusing pgid $g — it is THIS process's own group; the sweep would signal the driver"
        return 1
    fi
    before="$(group_members "$g" | wc -l | tr -d ' ')"
    log_line "EXEC-SCOPE sweep pgid=$g members=$before live=$(group_alive "$g" && echo yes || echo no)"
    [ "$QUIET" = 1 ] || group_members "$g" | sed 's/^/    member /'
    if ! group_alive "$g"; then
        log_line "  ✅ group $g is already gone — nothing to signal"
        return 0
    fi
    # ⛔ THE SIGNALS GO TO THE GROUP AND NOT TO THE MEMBER PIDS. Signalling members by pid is exactly
    # the anti-pattern this file exists for: the list is a snapshot, and a member that forks between
    # the read and the signal survives it. `-<pgid>` reaches the group by definition, and a member
    # that joined after the read is in it too.
    kill -TERM -- "-$g" 2>/dev/null
    while [ "$i" -lt "$((GRACE * 5))" ]; do
        group_alive "$g" || break
        sleep 0.2
        i=$((i + 1))
    done
    if group_alive "$g"; then
        log_line "  ⏱ group $g survived TERM for ${GRACE}s — escalating to KILL"
        kill -KILL -- "-$g" 2>/dev/null
        sleep 0.2
    fi
    if group_alive "$g"; then
        survived="$(group_members "$g" | wc -l | tr -d ' ')"
        warn "  ❌ LEAK: process group $g still has ${survived} member(s) after TERM+KILL — this is NOT reaped"
        group_members "$g" | sed 's/^/       survivor /' >&2
        return 1
    fi
    log_line "  ✅ group $g collected (members before: ${before})"
    return 0
}

# ── the complete arm ────────────────────────────────────────────────────────────────────────
# The subtree is created UNDER `$CGROUP_PARENT` and removed on teardown. Delegation is delegated: we
# create our own child cgroup and the CHILD moves ITSELF into it before `exec` (so every descendant
# inherits the membership without a fork race), and both `cgroup.procs` and `cgroup.events` are read
# back to prove what was in it and that it is empty.
# ⛔ NOT "move OURSELVES into it" — that was the wording here until #4307's second review round, and
# it is the exact design the header warns against: `cgroup.kill` SIGKILLs the writer, so a supervisor
# inside the subtree could never verify emptiness, print the reading or return the child's status.
CGROUP_PATH=""
cgroup_begin() { # sets CGROUP_PATH; returns nonzero when no subtree could be created
    # ⛔ NO COMMAND SUBSTITUTION AROUND THIS CALL. `$(cgroup_begin)` would run in a SUBSHELL, so the
    # mkdir and the bookkeeping below would happen in a process that has already exited. The path
    # therefore comes back in a variable.
    local cg="$CGROUP_PARENT/$PROG-$$-$(date +%s)-$RANDOM"
    CGROUP_PATH=""
    mkdir -p "$CGROUP_PARENT" 2>/dev/null || return 1
    mkdir "$cg" 2>/dev/null || return 1
    # ⛔ EMULATION SEAM — `EXEC_SCOPE_CGROUP_EMULATE=1` creates the control files a real cgroupfs
    # provides (`cgroup.procs`, `cgroup.kill`, `cgroup.events`). It exists because the cgroup arm CANNOT
    # be exercised on macOS and CI cannot assume a delegated subtree on Linux, and an arm that is only
    # ever claimed in prose is the false-PASS shape this repo refuses. It is a FIXED, named behaviour,
    # not a hook that runs an arbitrary command, and it creates only the three files the tool reads or
    # writes — so what it proves is precisely the tool's own file protocol, never a kernel behaviour.
    # A real delegation is still the only thing that proves the kill; the docs say so.
    if [ "${EXEC_SCOPE_CGROUP_EMULATE:-0}" = 1 ]; then
        : > "$cg/cgroup.procs" && : > "$cg/cgroup.kill" && printf 'populated 0\n' > "$cg/cgroup.events" \
            || { rmdir "$cg" 2>/dev/null; return 1; }
    fi
    CGROUP_PATH="$cg"
    return 0
}

# ⛔ THE WRAPPER STAYS OUTSIDE ITS OWN SCOPE, AND THAT IS NOT AN IMPLEMENTATION DETAIL.
# `cgroup.kill` SIGKILLs EVERY process in the subtree — including the one that writes it. A wrapper
# that moved ITSELF into the cgroup (the obvious "no fork race" design) would be killed by its own
# teardown: it could never verify emptiness, never print the reading, and never return the child's
# exit status, so a suite that failed would report as a signal and a suite that leaked would look
# signal-killed rather than leaky. So the CHILD moves ITSELF in as its first act, BEFORE `exec`ing
# the workload — which closes the fork race just as well (nothing has forked yet) without putting the
# supervisor inside the blast radius.
#
# ⛔ AND IT IS PERL THAT WRITES, NOT THE SUBSHELL. Under bash 3.2 (the `/bin/bash` on macOS) there is
# no `BASHPID`, so `$$` inside a subshell is the PARENT's pid — writing it would put the WRAPPER in
# the cgroup and reintroduce exactly the problem above. perl's `$$` is the real pid on every version.
cgroup_enter_and_exec() { # <cg> <cmd...> — writes own pid into cgroup.procs, then execs
    local cg="$1"; shift
    exec perl -e '
        my $f = shift @ARGV;
        open(my $fh, "<", "/dev/null") if 0;
        open(my $out, ">", $f) or exit 3;
        print $out "$$\n";
        close $out or exit 3;
        exec @ARGV;
        exit 124;          # could not start the child — the documented status, never perl-0
    ' -- "$cg/cgroup.procs" "$@"
}

cgroup_teardown() { # <cg> -> 0 clean, 1 survivors; prints the reading
    local cg="$1" procs
    [ -d "$cg" ] || { log_line "  ✅ cgroup $cg already gone"; return 0; }
    procs="$(wc -l < "$cg/cgroup.procs" 2>/dev/null | tr -d ' ')"
    if [ -w "$cg/cgroup.kill" ]; then
        log_line "EXEC-SCOPE cgroup-teardown path=$cg members_before=${procs:-unreadable} primitive=cgroup.kill"
        # `cgroup.kill` is the atomic whole-subtree SIGKILL (cgroup v2, kernel 5.14+). It is the ONLY
        # correct primitive here: it cannot be escaped by `setsid`, and it does not depend on a pid
        # list read a moment earlier.
        printf '1\n' > "$cg/cgroup.kill" 2>/dev/null || warn "  $PROG: could not write cgroup.kill at $cg"
    else
        # A kernel/tree without cgroup.kill: fall back to signalling the pids read from cgroup.procs.
        # STATED LIMIT — this is the pid-list shape, so a concurrent fork can escape it, and the
        # reading says which primitive ran so a survivor is not mistaken for a clean teardown.
        log_line "EXEC-SCOPE cgroup-teardown path=$cg members_before=${procs:-unreadable} primitive=per-pid (DEGRADED)"
        warn "  $PROG: $cg/cgroup.kill is not writable — falling back to per-pid signalling (a concurrent fork can escape this arm)"
        local p i=0
        while read -r p; do
            [ -n "$p" ] && [ "$p" != "$$" ] && kill -TERM "$p" 2>/dev/null
        done < "$cg/cgroup.procs" 2>/dev/null
        while [ "$i" -lt "$((GRACE * 5))" ]; do
            [ -r "$cg/cgroup.events" ] && ! grep -q '^populated 1' "$cg/cgroup.events" 2>/dev/null && break
            sleep 0.2
            i=$((i + 1))
        done
        while read -r p; do
            [ -n "$p" ] && [ "$p" != "$$" ] && kill -KILL "$p" 2>/dev/null
        done < "$cg/cgroup.procs" 2>/dev/null
    fi
    sleep 0.2
    if [ -r "$cg/cgroup.events" ] && grep -q '^populated 1' "$cg/cgroup.events" 2>/dev/null; then
        warn "  ❌ LEAK: cgroup $cg is still populated after the teardown"
        cat "$cg/cgroup.procs" 2>/dev/null | sed 's/^/       survivor pid /' >&2
        return 1
    fi
    # ⛔ THE EMULATION SEAM CLEANS UP AFTER ITSELF: a real cgroupfs removes its own control files when
    # the cgroup is rmdir'd, so an emulated one that left them behind would report "busy" on a
    # teardown that actually succeeded — a fixture artifact reported as a defect.
    if [ "${EXEC_SCOPE_CGROUP_EMULATE:-0}" = 1 ]; then
        rm -f "$cg/cgroup.procs" "$cg/cgroup.kill" "$cg/cgroup.events" 2>/dev/null
    fi
    rmdir "$cg" 2>/dev/null || { [ -e "$cg" ] && warn "  $PROG: cgroup $cg could not be removed (empty but busy?)"; }
    log_line "  ✅ cgroup $cg collected"
    return 0
}

# ── the run ─────────────────────────────────────────────────────────────────────────────────
SCOPE_KIND=""
SCOPE_ID=""       # cgroup path, or child pgid
CHILD_PID=""
TEARDOWN_DONE=0

teardown() {
    [ "$TEARDOWN_DONE" = 1 ] && return 0
    TEARDOWN_DONE=1
    case "$SCOPE_KIND" in
        cgroup) cgroup_teardown "$SCOPE_ID" ;;
        pgroup) [ -n "$SCOPE_ID" ] && sweep_group "$SCOPE_ID" ;;
    esac
}

run_scoped() {
    local kind rc=0
    [ "$#" -ge 1 ] || die "usage: $PROG -- <cmd> [args…]"
    select_mechanism
    kind="$SELECTED"
    SCOPE_KIND="$kind"

    if [ "$kind" = cgroup ]; then
        if cgroup_begin; then
            SCOPE_ID="$CGROUP_PATH"
        else
            if [ "$MECH" = cgroup ]; then die "could not create a cgroup under $CGROUP_PARENT"; fi
            warn "  $PROG: could not create a cgroup under $CGROUP_PARENT — DEGRADING to the process-group arm (which is escapable by setsid)"
            kind=pgroup; SCOPE_KIND=pgroup
        fi
    fi

    if [ "$kind" = cgroup ]; then
        # ⛔ ALREADY INSIDE THE SUBTREE'S PARENT, BUT NOT INSIDE THE SUBTREE. The child enters the
        # cgroup itself (see cgroup_enter_and_exec): no new process group is created, because group
        # membership is irrelevant once cgroup membership applies — and creating one here would
        # fight a caller that already isolated the shard (`run-bash-shards.sh` runs shards under
        # `set -m`).
        log_line "EXEC-SCOPE mechanism=cgroup pid=$$ child-tbd scope=$SCOPE_ID"
        cgroup_enter_and_exec "$SCOPE_ID" "$@" &
        CHILD_PID=$!
        log_line "EXEC-SCOPE child=$CHILD_PID enters $SCOPE_ID (wrapper stays OUTSIDE the kill subtree)"
        wait "$CHILD_PID"; rc=$?
    else
        # `setpgrp(0,0)` then `exec`: the child keeps perl's pid and already leads its own group, so
        # the recorded id IS the pgid — no fork, no window where we hold the wrong id. Perl is on
        # both platforms we ship to (verified darwin + the cell image); the fallback is stated.
        #
        # ⛔ `exit 124` IS NOT DECORATION (#4307 review finding 2). Without it a failed `exec` — a
        # mistyped path, a missing interpreter, an unexecutable target — falls off the end of `-e`
        # and returns PERL's status, which is 0. The wrapper then exits 0 having started nothing, so
        # a suite adopted onto it goes green having executed nothing: the false PASS this whole file
        # exists to prevent, on the arm that most hosts actually use.
        if command -v perl >/dev/null 2>&1; then
            log_line "EXEC-SCOPE mechanism=pgroup pid=$$ child-tbd scope=new-group"
            perl -e 'setpgrp(0,0); exec @ARGV; exit 124' -- "$@" &
            CHILD_PID=$!
            SCOPE_ID="$CHILD_PID"
            log_line "EXEC-SCOPE child=$CHILD_PID pgid=$SCOPE_ID (child leads its own group)"
            wait "$CHILD_PID"; rc=$?
        elif command -v setsid >/dev/null 2>&1; then
            log_line "EXEC-SCOPE mechanism=pgroup pid=$$ child-tbd scope=new-session (setsid)"
            setsid "$@" &
            CHILD_PID=$!
            SCOPE_ID="$CHILD_PID"
            log_line "EXEC-SCOPE child=$CHILD_PID pgid=$SCOPE_ID (setsid)"
            wait "$CHILD_PID"; rc=$?
        else
            # ⛔ THE DEGRADE IS LOUD, AND IT IS NOT A SCOPE. Without perl or setsid the child stays in
            # the CALLER's group, so signalling "the group" would signal the caller and its siblings.
            # The run still happens — refusing to run tests because a tool is missing would be a false
            # block — but nothing is claimed: scope=none, and the teardown says it did nothing.
            warn "  $PROG: neither perl nor setsid on PATH — running in the CALLER's group; NO scope is created and NOTHING is collected (descendants may outlive this run)"
            log_line "EXEC-SCOPE mechanism=none pid=$$ scope=none"
            "$@"
            return $?
        fi
    fi

    # Teardown is INSIDE the normal path as well as in the trap. The trap covers the abnormal exits
    # (INT/TERM/HUP, and EXIT for anything that slips through); running it here makes the normal
    # completion deterministic and lets its verdict affect the exit status — which is the whole
    # point, since "exited 0 but left processes behind" is the false PASS #3011 named.
    if ! teardown; then
        warn "  $PROG: the scope did NOT come back empty — reporting failure rather than a clean exit"
        [ "$rc" -eq 0 ] && rc=1
    fi
    return "$rc"
}

# ── entry ───────────────────────────────────────────────────────────────────────────────────
case "${1:-}" in
    --help|-h) sed -n '2,80p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --explain)
        select_mechanism
        printf 'mechanism=%s\n' "$SELECTED"
        if [ "$SELECTED" = cgroup ]; then printf 'scope=%s\n' "$CGROUP_PARENT"; else printf 'scope=process-group (escapable by setsid; macOS has no cgroup)\n'; fi
        exit 0 ;;
    --sweep-group)
        shift
        [ "$#" -ge 1 ] || die "--sweep-group needs a pgid"
        sweep_group "$1"; exit $? ;;
    --) shift ;;
esac

trap 'teardown; exit 143' TERM
trap 'teardown; exit 130' INT
trap 'teardown; exit 129' HUP
trap 'teardown' EXIT

run_scoped "$@"
exit $?
