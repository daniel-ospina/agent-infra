#!/usr/bin/env bash
# check-killmode-audit.sh — `KillMode=process` may not be shipped without a recorded reason AND a
# named containment (agent-infra#1142).
#
# ── WHY THIS EXISTS ─────────────────────────────────────────────────────────────────────────────
# `KillMode=process` is systemd's documented anti-pattern: on a unit stop it signals the MAIN process
# and leaves every descendant alive. `KillMode=control-group` is the DEFAULT because it collects the
# unit's whole cgroup, and — the property that matters here — **cgroup membership is not escapable by
# `setsid()`**: a child that changes session or process group stays in the parent's cgroup, so systemd
# still owns it. `process` is exactly the directive that switches that guarantee off.
#
# The measured consequence (#1142): three children of `tests/review-pr/run.sh` runners sat at ~50% of
# a core each for SIXTEEN DAYS, inside a nested fixture tree, respawning whenever a child was killed
# because the parent loop survived. Host load 379 → 81 after killing the children AND their drivers.
# Nothing owned them: re-parented, no session, no transcript, cwd in a fixture tree that no longer
# belonged to anything.
#
# ── WHAT THIS SCRIPT DECIDES, AND WHAT IT DELIBERATELY DOES NOT ─────────────────────────────────
# It does NOT say "every `process` is wrong". FOUR shipped units use it deliberately and their
# reasons are recorded decisions (#2402, #2716, and #4454 — `eldato-ai-drainer.service`, a `Type=oneshot`
# tick that backgrounds detached lanes and returns, so the `control-group` default SIGTERMs every lane it
# dispatched the instant the tick exits): a supervisor that backgrounds detached workers, or
# that owns the SHARED tmux server, would have its own work SIGKILLed by a cgroup teardown. Reversing
# those is a REOPEN, argued on their issues — never a tidy-up here.
#
# What this script refuses is a `process` unit that records a reason but no CONTAINMENT. `process`
# leaves the unit's cgroup accumulating every worker it ever detached, and nothing in systemd will
# ever collect them. So the directive is only defensible when something ELSE owns those processes.
# Every shipped `process` unit must therefore carry BOTH:
#
#   # KILLMODE-PROCESS-JUSTIFIED(#<issue>): <why process is required — the failure control-group causes>
#   # KILLMODE-CONTAINMENT(#<issue>): <the mechanism that collects what this unit detaches>
#
# Two markers, not one, because they answer different questions and the second is the one that was
# missing on all three units when #1142 was filed. A single marker would have been satisfied by the
# reason alone — which is exactly the state that leaked for 16 days.
#
# ⛔ WHAT THIS RULE MEASURES, AND WHAT IT CANNOT — stated because the difference is the whole review
# finding this line was added for (#4307). It measures that a containment is NAMED, in the unit's own
# file, in a form an operator can grep. It CANNOT verify that the named mechanism runs: a shipped
# marker named `scripts/lib/exec-scope.sh` as the wrapper collecting a worker's subtree while no
# dispatch path invoked it, and this audit certified it — a record asserting a mechanism nothing ran.
# So the marker is the AUTHOR's claim and the audit is a presence check. Any marker naming a mechanism
# must name one that is invoked by something a test asserts, or say plainly that it is not yet
# (adoption of `exec-scope.sh` is tracked on issue #4329). Removing the containment rule instead is
# not an option: arm 3 below is the state that leaked for sixteen days, and it is a real failure.
#
# ── macOS: ALREADY CORRECT, AND MEASURED RATHER THAN ASSUMED ────────────────────────────────────
# launchd's analogue of the anti-pattern is `AbandonProcessGroup`, which tells launchd NOT to signal
# the job's process group on teardown. This audit counts it across the shipped plists it can SEE and
# REQUIRES ZERO. The correct statement is not "we fixed macOS" — there is nothing to fix: launchd
# already collects the group, and no plist we ship opts out. The count is printed so that claim is a
# reading rather than a belief, and so the first plist that sets it trips this audit.
#
# ⛔ AND "the plists it can see" IS NOT "EVERY SHIPPED PLIST" (#4307 review finding 7). The glob is
# non-recursive, so four shipped plist directories (`conflict-rebase/`, `harness-apply/`, `reaper/`,
# `runner-autoscale/`) are outside this population — 19 read, 23 shipped at review time. The sentence
# said "every" until #4307; the enumeration fix is deferred to issue #4329 rather than silently
# claimed, because a population that is narrower than its label is the same defect as a `cgroup=`
# column that prints `unreadable` over a successful read.
#
# ── USAGE / EXIT ───────────────────────────────────────────────────────────────────────────────
#   bash scripts/check-killmode-audit.sh            # audit the checkout; 0 = clean, 1 = violation
#   bash scripts/check-killmode-audit.sh --verbose  # also print every unit read and its directive
#   KILLMODE_AUDIT_ROOT=<dir> bash scripts/check-killmode-audit.sh   # audit another root (fixtures)
#
# Exit 0 clean · 1 violation · 2 the audit could not read its population (fail closed, never "clean").
#
# ⛔ AN UNREADABLE POPULATION IS NOT A CLEAN ONE. If no unit file is found at all, this exits 2 and
# says so: a tree with no units would otherwise pass every assertion vacuously, which is the
# "an enforcer whose condition can never fire" shape this repo treats as category A.

set -uo pipefail

ROOT="${KILLMODE_AUDIT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
VERBOSE=0
for a in "$@"; do
    case "$a" in
        --verbose|-v) VERBOSE=1 ;;
        -h|--help) sed -n '2,50p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) printf 'check-killmode-audit: unknown argument %s\n' "$a" >&2; exit 2 ;;
    esac
done

UNIT_DIR="$ROOT/templates/systemd"
PLIST_DIR="$ROOT/templates/launchd"

units_seen=0
violations=0
v() { printf '❌ %s\n' "$1"; violations=$((violations + 1)); }
# ⛔ NOT `say`. macOS ships /usr/bin/say (text-to-speech): a helper with that name that is ever
# missing — a slice of this file executed in a fresh shell, a stale worktree — does not log, it
# SPEAKS the audit line aloud (#2910). The name is `log_line`, the one print helper this repo uses.
log_line() { [ "$VERBOSE" = 1 ] && printf '%s\n' "$1"; return 0; }

# A marker must be in the unit's own text (the SAME file that carries the directive) — a justification
# parked in a README is invisible to the operator reading the unit under `systemctl cat`.
marker_re() { # <marker-name> <file> -> the marker line, or empty
    # ⛔ LEADING WHITESPACE IS ALLOWED, because the renderers carry these markers inside indented code
    # (`    # KILLMODE-PROCESS-JUSTIFIED(#2716): …`). A column-0 anchor matched none of them and
    # reported "justified=no" over a file that had one — a false violation, which is the direction
    # that gets an audit switched off.
    grep -oE "^[[:space:]]*#[[:space:]]*$1\(#[0-9]+\):[[:space:]]*[^[:space:]].*" "$2" 2>/dev/null | head -1
}

# ── population ────────────────────────────────────────────────────────────────────────────────
# `nullglob` off deliberately: an unmatched glob must stay literal and fail the `-f` test, so a
# missing template directory reads as "read nothing" (exit 2) rather than as "zero violations".
shopt -s nullglob
unit_files=("$UNIT_DIR"/*.service)
shopt -u nullglob

if [ "${#unit_files[@]}" -eq 0 ]; then
    printf '❌ check-killmode-audit: read NO unit files under %s — the audit cannot certify an empty\n' "$UNIT_DIR"
    printf '   population (a tree with no units would pass every assertion vacuously).\n'
    exit 2
fi

printf '── systemd units: KillMode audit (%s) ──\n' "$UNIT_DIR"
for f in "${unit_files[@]}"; do
    units_seen=$((units_seen + 1))
    # ⛔ LAST-WINS, like systemd. A unit carrying BOTH `KillMode=process` and `KillMode=control-group`
    # is decided by the LAST directive (systemd.service(5)), so reading "does it contain process?"
    # would pass a unit whose effective mode is something else entirely. The effective value is what
    # is audited; the duplicate itself is a separate failure below.
    #
    # ⛔ AND THE `=` MAY BE SURROUNDED BY WHITESPACE, which systemd.syntax(7) states outright:
    # "Whitespace immediately before or after the `=` is ignored." An anchored `KillMode=` matched
    # none of those spellings, so `KillMode = process` — the form an operator is most likely to type
    # — was read as NO DIRECTIVE and the audit reported "inherits control-group, the default" and
    # exited 0. The gate whose only job is to catch that unit certified it. (This lesson is already
    # recorded twice in this repo: `scripts/disk-reaper.test.sh` and `scripts/cell-home-migrate.test.sh`.)
    # The dead `count_process` grep that used to sit here is gone: it read the file and nothing ever
    # consulted it, which is the "instrument that cannot answer its own question" shape.
    effective="$(grep -E '^[[:space:]]*KillMode[[:space:]]*=' "$f" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '[:space:]')"
    count_all="$(grep -cE '^[[:space:]]*KillMode[[:space:]]*=' "$f" 2>/dev/null || true)"
    name="$(basename "$f")"

    if [ "${count_all:-0}" -gt 1 ]; then
        v "$name carries ${count_all} KillMode= directives — systemd takes the LAST, so the mode an
   operator reads first may not be the one in force. Exactly one directive per unit."
    fi

    case "${effective:-}" in
        "" )
            # No directive at all: control-group is systemd's default, which is what we want. Say so
            # rather than treating absence as a violation — absence is the CORRECT state.
            log_line "  $name: (no KillMode= — inherits control-group, the default)" ;;
        control-group|mixed)
            # `mixed` sends SIGTERM to the main process only and SIGKILL to the whole cgroup — it is
            # not the anti-pattern (the cgroup IS collected), so it is not refused here. It is
            # reported because #2402 measured it killing the shared tmux server, which is a reason to
            # prefer `process` on the two units that own one, not a violation of this audit.
            log_line "  $name: KillMode=$effective (cgroup collected)" ;;
        process )
            just="$(marker_re KILLMODE-PROCESS-JUSTIFIED "$f")"
            cont="$(marker_re KILLMODE-CONTAINMENT "$f")"
            if [ -z "$just" ]; then
                v "$name: KillMode=process with NO 'KILLMODE-PROCESS-JUSTIFIED(#<issue>): …' marker.
   \`process\` is the documented anti-pattern: it signals the main process and leaves every descendant
   alive — and cgroup membership cannot be escaped with setsid(), so \`control-group\` is the mode that
   actually collects them. Either switch to \`control-group\`, or record the failure that mode causes
   here (agent-infra#1142)."
            fi
            if [ -z "$cont" ]; then
                v "$name: KillMode=process with NO 'KILLMODE-CONTAINMENT(#<issue>): …' marker.
   \`process\` leaves this unit's cgroup accumulating every worker it ever detached, and nothing in
   systemd will collect them — the 16-day / 1.5-core leak #1142 measured. Name the mechanism that
   DOES own them (the dispatcher's own scope, the pi pool reaper, tmux session teardown, …)."
            fi
            [ -n "$just" ] && [ -n "$cont" ] && log_line "  $name: KillMode=process JUSTIFIED + CONTAINED"
            [ -n "$just" ] && [ -n "$cont" ] && log_line "    $just"
            [ -n "$just" ] && [ -n "$cont" ] && log_line "    $cont"
            ;;
        * )
            v "$name: unrecognised KillMode='$effective'. Only control-group (the default), mixed and
   process (with markers) are reviewed here; an unknown mode must not pass as clean." ;;
    esac
done

# ── renderers: a unit built in shell is still a unit we ship ──────────────────────────────────
# `install-controller-service.sh` renders its ExecStart/directives from an argument array rather than
# a template file, so the template audit above cannot see it. It is enumerated explicitly and held to
# the same two-marker rule; the marker is read from the SAME heuristic (near the directive) because
# the renderer is one file, not one unit.
printf '\n── renderers that emit a unit ──\n'
# ⛔ A RENDERER IS AUDITED BY THE SAME RULE, and the population is explicit rather than globbed: these
# are the scripts that either emit a unit or REFUSE on one. `install-drainer-timer.sh` is here because
# #4454 is the case the template audit alone could not have prevented — the template is only half of a
# `Type=oneshot` dispatcher's contract, and the installer that WRITES it now refuses a unit whose
# effective `KillMode=` is not `process`, so its own refusal text has to carry the markers too.
for r in "$ROOT/scripts/install-controller-service.sh" "$ROOT/scripts/install-repair-service.sh" \
         "$ROOT/scripts/orchestrator-harness/install-drainer-timer.sh"; do
    [ -f "$r" ] || continue
    rn="$(basename "$r")"
    if grep -qE 'KillMode[[:space:]]*=[[:space:]]*process' "$r" 2>/dev/null; then
        just="$(marker_re KILLMODE-PROCESS-JUSTIFIED "$r")"
        cont="$(marker_re KILLMODE-CONTAINMENT "$r")"
        if [ -z "$just" ] || [ -z "$cont" ]; then
            v "$rn emits or asserts KillMode=process without both markers (justified=${just:+yes}${just:-no}, containment=${cont:+yes}${cont:-no})."
        else
            log_line "  $rn: renders KillMode=process — JUSTIFIED + CONTAINED"
        fi
    else
        log_line "  $rn: (no KillMode=process)"
    fi
done

# ── macOS: the analogue, counted rather than asserted ────────────────────────────────────────
printf '\n── launchd plists: AbandonProcessGroup (the macOS analogue) ──\n'
shopt -s nullglob
plists=("$PLIST_DIR"/*.plist)
shopt -u nullglob
if [ "${#plists[@]}" -eq 0 ]; then
    printf '❌ check-killmode-audit: read NO plists under %s — the macOS half of this audit certified\n' "$PLIST_DIR"
    printf '   an empty population, which is not the same as a clean one.\n'
    exit 2
fi
abandon=0
for p in "${plists[@]}"; do
    # ⛔ THE VALUE, NOT THE KEY (#4307 round 2). `<key>AbandonProcessGroup</key><false/>` is launchd's
    # SAFE default written out explicitly — the opposite of opting out — and a key-presence grep
    # failed it while asserting the plist disables group teardown. A violation whose sentence is
    # untrue is how a correct file gets "fixed" into a wrong one. So the arm reads the token that
    # follows the key, and a key whose value it cannot read is reported as exactly that.
    grep -q 'AbandonProcessGroup' "$p" 2>/dev/null || continue
    val="$(grep -A1 'AbandonProcessGroup' "$p" 2>/dev/null | tail -1 || true)"
    case "$val" in
        *'<true'*)  abandon=$((abandon + 1))
                    v "$(basename "$p") SETS AbandonProcessGroup true — launchd will NOT signal the
   job's process group on teardown, so its children can outlive it BY DESIGN. That plist can never
   reap what it starts (#1142)." ;;
        *'<false'*) ;;   # the default, spelled out — nothing to fix and nothing to report
        *)          v "$(basename "$p") carries an AbandonProcessGroup key with NO readable value —
   the audit cannot certify it either way. A key it cannot read is not a key that is absent." ;;
    esac
done
printf '   plists read: %s   with AbandonProcessGroup: %s\n' "${#plists[@]}" "$abandon"
if [ "$abandon" -eq 0 ]; then
    printf '   ✅ macOS is already correct: launchd collects the job process group, and no shipped plist\n'
    printf '      opts out. Nothing to fix here — that is a measurement, not an absence of review.\n'
fi

printf '\n── verdict ──\n'
if [ "$violations" -eq 0 ]; then
    printf '✅ %s unit(s) + %s plist(s) audited: no unjustified KillMode=process, no AbandonProcessGroup.\n' \
        "$units_seen" "${#plists[@]}"
    exit 0
fi
printf '❌ %s violation(s) across %s unit(s) and %s plist(s).\n' "$violations" "$units_seen" "${#plists[@]}"
exit 1
