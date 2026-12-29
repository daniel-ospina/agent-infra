#!/usr/bin/env bash
# check-killmode-audit.test.sh — the suite for the `KillMode=process` audit (agent-infra#1142).
#
# ⛔ THE POINT OF THIS SUITE IS THE ARM THAT WOULD HAVE FAILED TODAY'S TREE. Before this change, all
# three shipped `process` units carried a REASON (#2402, #2716) and no CONTAINMENT — and none of them
# failed anything, because nothing read the directive at all. So the audit's load-bearing rule is not
# "is there a comment"; it is "does the unit say who collects what `process` leaves behind". Arm 4
# below is exactly that state, and a mutation that drops the containment check must make it RED.
#
# The tree arm is the other half: an audit that only ever sees fixtures cannot tell you whether the
# REAL templates still pass, and a green fixture suite over a red tree is the shape this repo calls a
# false PASS.
#
# Hermetic: every arm builds its own root under $TMPDIR and drives the SHIPPED audit through
# `KILLMODE_AUDIT_ROOT`. Nothing here reads or writes a real unit, and no systemd is required
# (this suite must run on macOS, where there is none).
#
# Runtime: seconds. No sleeps, no network, no subprocesses beyond grep/sed.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
AUDIT="$HERE/check-killmode-audit.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/killmode-audit.XXXXXX")" || exit 2
trap 'rm -rf "$T"' EXIT

fails=0
ck() { # ck <rc-that-must-be-0> <name>

    if [ "$1" -eq 0 ]; then printf 'PASS %s\n' "$2"; else printf 'FAIL %s\n' "$2"; fails=$((fails + 1)); fi
}
ck_rc() { # ck_rc <expected> <actual> <name>
    if [ "$1" = "$2" ]; then printf 'PASS %s\n' "$3"; else printf 'FAIL %s (expected rc %s, got %s)\n' "$3" "$1" "$2"; fails=$((fails + 1)); fi
}


has() { # has <text> <needle> -> 0 when the needle occurs literally in the text
    # ⛔ NOT `printf … | grep -q`: a `grep -q` that exits on the first match closes the pipe under the
    # writer, and this repo bans that shape (scripts/check-no-sigpipe-grep.sh). The test is a substring
    # check, so `case` says it directly — no fork, no pipe, nothing to get SIGPIPE.
    case "$1" in
        *"$2"*) return 0 ;;
    esac
    return 1
}

# ── fixture builders ────────────────────────────────────────────────────────────────────────────
# A root must carry BOTH populations or the audit refuses with 2 (an empty population is not a clean
# one), so every fixture gets a plist directory — with one clean plist unless an arm plants the
# anti-pattern there.
mkroot() { # mkroot <dir>
    mkdir -p "$1/templates/systemd" "$1/templates/launchd" "$1/scripts"
    cat > "$1/templates/launchd/com.fixture.clean.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Label</key><string>com.fixture.clean</string></dict></plist>
PLIST
    printf '#!/usr/bin/env bash\ntrue\n' > "$1/scripts/install-controller-service.sh"
    printf '#!/usr/bin/env bash\ntrue\n' > "$1/scripts/install-repair-service.sh"
}

unit() { # unit <root> <name> <body...>
    local r="$1" n="$2"; shift 2
    { printf '[Service]\nExecStart=/bin/true\n'; printf '%s\n' "$@"; } > "$r/templates/systemd/$n"
}

JUSTIFIED='# KILLMODE-PROCESS-JUSTIFIED(#2716): a pass backgrounds its workers and returns.'
CONTAINED='# KILLMODE-CONTAINMENT(#1142): the dispatcher .rc/.end owns them; the pi pool census owns a reparent.'

run_audit() { # run_audit <root> -> sets OUT / RC
    OUT="$(KILLMODE_AUDIT_ROOT="$1" bash "$AUDIT" 2>&1)"
    RC=$?
}

printf '── the SHIPPED tree ──\n'
run_audit "$ROOT"
ck_rc 0 "$RC" "the real tree passes the audit (templates/systemd + templates/launchd)"
# ⛔ THE POPULATION GROWS WITH EVERY SHIPPED UNIT, AND THAT IS THE POINT OF THE COUNT (agent-infra#4428):
# `templates/systemd/eldato-runner-orphans.service` landed (the periodic runner-orphan reaper) on top
# of #3372's 13 units, so 13 units became 14. A stale constant here reddens on a HEALTHY tree, and the
# temptation when that happens is to "fix" it by deleting the assertion — which would remove the only
# reading that catches a unit that is shipped and never audited. Bump the number, never the assertion.
# #4966 retired com.eldato.corruption-canary (19 -> 18); #5015 added com.eldato.owner-question-watch.plist (18 -> 19).
ck "$(has "$OUT" '14 unit(s) + 19 plist(s) audited' && echo 0 || echo 1)" \
   "…and it states the population it read (14 units, 19 plists)"
ck "$(has "$OUT" 'macOS is already correct' && echo 0 || echo 1)" \
   "…and it says macOS is correct rather than silently skipping it"
# `--verbose` must name each justified unit AND both markers, so an operator can read the recorded
# reason without opening the template. Asserted separately because the default run is deliberately
# quiet (one line per clean unit), and a suite that only ever reads the quiet form would not notice
# the verbose form going silent.
OUT="$(KILLMODE_AUDIT_ROOT="$ROOT" bash "$AUDIT" --verbose 2>&1)"
ck "$(has "$OUT" 'eldato-orchestrator.service: KillMode=process JUSTIFIED + CONTAINED' && echo 0 || echo 1)" \
   "…--verbose names each justified unit"
ck "$(has "$OUT" 'KILLMODE-PROCESS-JUSTIFIED(#2402)' && echo 0 || echo 1)" \
   "…and prints the marker lines, so the recorded reason is readable without opening the template"
# ⛔ THE #4454 UNIT IS THE ONE THIS AUDIT COULD NOT SEE, so its presence is asserted BY NAME rather than
# trusted to a population count. `eldato-ai-drainer.service` is `Type=oneshot` and backgrounds detached
# lanes: without `KillMode=process` systemd collects them the moment the tick exits, and every lane died
# at exit 143 after 1-3 turns, 24/7. A count-based assertion (`13 units`) would have stayed green through
# exactly this defect — the unit existed and passed the audit because it carried NO directive at all.
ck "$(has "$OUT" 'eldato-ai-drainer.service: KillMode=process JUSTIFIED + CONTAINED' && echo 0 || echo 1)" \
   "…and the #4454 drainer tick is audited BY NAME (a population count would not have caught it)"
# …and the INSTALLER that renders the unit is in the renderer arm, for the same reason one layer over:
# the template is only half of the contract, and the refusal path that guards it must carry the markers.
ck "$(has "$OUT" 'install-drainer-timer.sh: renders KillMode=process — JUSTIFIED + CONTAINED' && echo 0 || echo 1)" \
   "…and the installer that renders that unit is audited as a renderer (its refusal carries both markers)"

printf '\n── arm 1: a unit with no KillMode= (the DEFAULT, control-group) ──\n'
R="$T/a1"; mkroot "$R"; unit "$R" a.service "Restart=always"
run_audit "$R"
ck_rc 0 "$RC" "no directive at all is CLEAN (absence is the correct state, not a violation)"

printf '\n── arm 2: KillMode=process with NO markers — the anti-pattern ──\n'
R="$T/a2"; mkroot "$R"; unit "$R" bare.service "KillMode=process"
run_audit "$R"
ck_rc 1 "$RC" "KillMode=process without markers FAILS the audit"
ck "$(has "$OUT" 'bare.service: KillMode=process with NO' && echo 0 || echo 1)" \
   "…and the violation NAMES the unit"
ck "$(has "$OUT" 'documented anti-pattern' && echo 0 || echo 1)" \
   "…and says why the directive is the anti-pattern"

printf '\n── arm 3: the reason WITHOUT the containment — the state that leaked for 16 days ──\n'
R="$T/a3"; mkroot "$R"; unit "$R" reason-only.service "$JUSTIFIED" "KillMode=process"
run_audit "$R"
ck_rc 1 "$RC" "a REASON with no CONTAINMENT still FAILS (the reason alone was satisfied before #1142)"
ck "$(has "$OUT" "NO 'KILLMODE-CONTAINMENT" && echo 0 || echo 1)" \
   "…and the violation names the containment marker specifically"

printf '\n── arm 4: both markers present ──\n'
R="$T/a4"; mkroot "$R"; unit "$R" justified.service "$JUSTIFIED" "$CONTAINED" "KillMode=process"
run_audit "$R"
ck_rc 0 "$RC" "a justified AND contained process unit passes"

printf '\n── arm 5: control-group / mixed are not the anti-pattern ──\n'
R="$T/a5"; mkroot "$R"; unit "$R" cg.service "KillMode=control-group"; unit "$R" mx.service "KillMode=mixed"
run_audit "$R"
ck_rc 0 "$RC" "control-group and mixed pass — the cgroup IS collected, so neither needs a marker"

printf '\n── arm 6: a duplicate KillMode directive ──\n'
R="$T/a6"; mkroot "$R"; unit "$R" dup.service "KillMode=control-group" "KillMode=process"
run_audit "$R"
ck_rc 1 "$RC" "two KillMode= lines FAIL (systemd takes the LAST, so the mode read first may not be in force)"
ck "$(has "$OUT" 'carries 2 KillMode= directives' && echo 0 || echo 1)" \
   "…and the violation states the count it read"
# ⛔ THE T5 DUPLICATE RULE HAD NO MUTATION ROW (#4307 review, mutation table): its rc alone would not
# catch it, because the last-wins `process` still fails for missing markers — its coverage is a TEXT
# assertion, so deleting that assertion removes the only evidence the rule fires. mut_gone 6 is that
# evidence, and it deliberately deletes ONLY the duplicate rule.

printf '\n── arm 6b: white space around the `=` (systemd.syntax(7): "Whitespace immediately\n   before or after the `=` is ignored") ──\n'
# ⛔ THE SPELLING THE REVIEW FOUND CERTIFIED CLEAN (#4307 finding 4). `KillMode = process` is valid
# systemd and is the form an operator is most likely to type, so an anchored `KillMode=` read it as
# NO DIRECTIVE — "inherits control-group, the default" — and the gate whose ONLY job is to catch that
# unit exited 0 on it.
R="$T/a6b"; mkroot "$R"; unit "$R" spaced.service "KillMode = process"
run_audit "$R"
ck_rc 1 "$RC" "'KillMode = process' (space before the =) FAILS the audit"
ck "$(has "$OUT" "NO 'KILLMODE-PROCESS-JUSTIFIED" && echo 0 || echo 1)" \
   "…and it is reported as an UNJUSTIFIED process unit, not as 'no directive'"
R="$T/a6c"; mkroot "$R"; unit "$R" spaced2.service "KillMode= process"
run_audit "$R"
ck_rc 1 "$RC" "'KillMode= process' (space after the =) FAILS the audit too"
R="$T/a6d"; mkroot "$R"; unit "$R" spaceddup.service "KillMode=control-group" "KillMode = process"
run_audit "$R"
ck_rc 1 "$RC" "a duplicate directive using the SPACED spelling FAILS (systemd takes the last of them)"
ck "$(has "$OUT" 'carries 2 KillMode= directives' && echo 0 || echo 1)" \
   "…and the duplicate is counted, not silently merged into one"

printf '\n── arm 7: an unrecognised KillMode ──\n'
R="$T/a7"; mkroot "$R"; unit "$R" odd.service "KillMode=none"
run_audit "$R"
ck_rc 1 "$RC" "an unknown mode FAILS — it must not fall through a gap and read as clean"

printf '\n── arm 8: the macOS analogue ──\n'
R="$T/a8"; mkroot "$R"; unit "$R" clean.service "Restart=always"
cat > "$R/templates/launchd/com.fixture.abandon.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>AbandonProcessGroup</key><true/></dict></plist>
PLIST
run_audit "$R"
ck_rc 1 "$RC" "a plist setting AbandonProcessGroup FAILS — that job can never reap its children"
ck "$(has "$OUT" 'com.fixture.abandon.plist SETS AbandonProcessGroup true' && echo 0 || echo 1)" \
   "…and the violation NAMES the plist AND the value it read"

printf '\n── arm 8b: a plist that SPELLS OUT the safe default (key present, value false) ──\n'
# ⛔ THE VALUE, NOT THE KEY (#4307 round 2). `<key>AbandonProcessGroup</key><false/>` is launchd's
# default written explicitly — the opposite of opting out — and a key-presence grep failed it with a
# sentence asserting the plist disables group teardown. A gate whose finding is untrue is how a
# correct file gets "fixed" into a wrong one.
R="$T/a8b"; mkroot "$R"; unit "$R" clean.service "Restart=always"
cat > "$R/templates/launchd/com.fixture.false.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>AbandonProcessGroup</key>
<false/></dict></plist>
PLIST
run_audit "$R"
ck_rc 0 "$RC" "AbandonProcessGroup = false is CLEAN (it is the default, spelled out)"
ck "$(has "$OUT" 'com.fixture.false.plist' && echo 1 || echo 0)" \
   "…and it is not named as a violation"

printf '\n── arm 9: a RENDERER that emits the directive ──\n'
R="$T/a9"; mkroot "$R"; unit "$R" clean.service "Restart=always"
printf '#!/usr/bin/env bash\nprintf "KillMode=process\\n"\n' > "$R/scripts/install-controller-service.sh"
run_audit "$R"
ck_rc 1 "$RC" "an installer that renders KillMode=process without markers FAILS"
printf '%s\n%s\n' "$JUSTIFIED" "$CONTAINED" >> "$R/scripts/install-controller-service.sh"
run_audit "$R"
ck_rc 0 "$RC" "…and passes once the renderer carries both markers"

printf '\n── arm 10: an EMPTY population is not a clean one ──\n'
R="$T/a10"; mkdir -p "$R/templates/systemd" "$R/templates/launchd" "$R/scripts"
run_audit "$R"
ck_rc 2 "$RC" "no unit files at all => rc 2 (the audit refuses to certify an empty population)"
R="$T/a10b"; mkroot "$R"; rm -f "$R"/templates/launchd/*.plist
run_audit "$R"
ck_rc 2 "$RC" "no plists => rc 2 (the macOS half must not pass vacuously)"

printf '\n── mutations: each check must be load-bearing ──\n'
# ── mutations: each check must be load-bearing ─────────────────────────────────────────────────
# ⛔ THE ASSERTION IS "THIS RULE'S VERDICT DISAPPEARS WHEN THE RULE IS DELETED", not "the exit code
# changed". An rc comparison is the weaker test: two different violations share one exit code, so
# deleting a rule while another still fails leaves rc at 1 and an rc-based arm passes having proved
# nothing (the first draft of this section did exactly that, twice). Each mutation therefore names the
# VERDICT TEXT that must be present before and absent after; a rule whose removal leaves the audit
# saying the same thing was not load-bearing, whatever the exit status.
mut_gone() { # mut_gone <name> <sed-expr> <root> <text-that-must-disappear> <label>
    local name="$1" expr="$2" root="$3" needle="$4" label="$5" m="$T/mut-$1.sh"
    local before after
    before="$(KILLMODE_AUDIT_ROOT="$root" bash "$AUDIT" 2>&1)"
    sed "$expr" "$AUDIT" > "$m"
    if cmp -s "$AUDIT" "$m"; then
        printf 'FAIL %s (mutation did not change the file — the sed no longer matches)\n' "$label"
        fails=$((fails + 1)); return
    fi
    after="$(KILLMODE_AUDIT_ROOT="$root" bash "$m" 2>&1)"
    case "$before" in
        *"$needle"*) : ;;
        *) printf 'FAIL %s (the CONTROL does not carry "%s" — the arm is vacuous)\n' "$label" "$needle"
           fails=$((fails + 1)); return ;;
    esac
    case "$after" in
        *"$needle"*) printf 'FAIL %s (still says "%s" — the rule is not load-bearing)\n' "$label" "$needle"
                     fails=$((fails + 1)) ;;
        *) printf 'PASS %s ("%s" gone after the rule was removed)\n' "$label" "$needle" ;;
    esac
}

mut_gone 1 '/if \[ -z "\$cont" \]; then/,/^            fi$/d' "$T/a3" "NO 'KILLMODE-CONTAINMENT" \
    "drop the CONTAINMENT check => the reason-only unit stops reporting a containment violation"
mut_gone 2 '/if \[ -z "\$just" \]; then/,/^            fi$/d' "$T/a2" "NO 'KILLMODE-PROCESS-JUSTIFIED" \
    "drop the JUSTIFICATION check => the bare unit stops reporting a justification violation"
mut_gone 3 "s/grep -q 'AbandonProcessGroup'/grep -q 'AbandonProcessGroupNEVER'/" \
    "$T/a8" "SETS AbandonProcessGroup true" \
    "drop the AbandonProcessGroup rule => the plist stops being named"

# ⛔ THE SPACED SPELLING'S MUTANT IS THE ANCHOR ITSELF: put `KillMode=` back (no whitespace tolerance)
# and the spaced unit stops being read at all, so the violation text disappears. This is the guard for
# finding 4 — the rule that certified `KillMode = process` clean and exited 0.
mut_gone 5 's/KillMode\[\[:space:\]\]\*=/KillMode=/g' "$T/a6b" "NO 'KILLMODE-PROCESS-JUSTIFIED" \
    "anchor the directive at 'KillMode=' => 'KillMode = process' reads as NO directive and passes"

# ⛔ THE FOURTH ARM IS AN RC ASSERTION, AND SAYS WHY. Its rule is a REFUSAL whose message prints
# BEFORE it exits, so deleting the exit leaves the same words on stdout and only the STATUS changes —
# a text-based arm would be blind to it. `mut_rc` requires the status to move from the refusal (2) to
# the false pass the mutation creates (0), which is the exact wrong answer this repo cares about.
mut_rc() { # mut_rc <name> <sed-expr> <root> <expected-rc-after> <label>
    local name="$1" expr="$2" root="$3" want="$4" label="$5" m="$T/mut-$1.sh" rc before
    KILLMODE_AUDIT_ROOT="$root" bash "$AUDIT" >/dev/null 2>&1; before=$?
    sed "$expr" "$AUDIT" > "$m"
    if cmp -s "$AUDIT" "$m"; then
        printf 'FAIL %s (mutation did not change the file)\n' "$label"; fails=$((fails + 1)); return
    fi
    KILLMODE_AUDIT_ROOT="$root" bash "$m" >/dev/null 2>&1; rc=$?
    if [ "$rc" = "$want" ] && [ "$rc" != "$before" ]; then
        printf 'PASS %s (rc %s -> %s)\n' "$label" "$before" "$rc"
    else
        printf 'FAIL %s (rc %s -> %s; wanted %s)\n' "$label" "$before" "$rc" "$want"
        fails=$((fails + 1))
    fi
}
mut_rc 4 's/^    exit 2$/    exit 0 # mutated: the refusal is now a PASS/' "$T/a10" 0 \
    "turn the empty-population REFUSAL into a pass => an empty tree reports clean"
# ⛔ AND THE PLIST VALUE'S MUTANT: go back to counting the KEY (`grep -c AbandonProcessGroup`) and the
# `<false/>` plist is failed again — rc 0 -> 1.
mut_rc 7 "s/^    grep -q 'AbandonProcessGroup' \"\$p\" 2>\/dev\/null || continue$/    :/" \
    "$T/a8b" 1 \
    "count the KEY instead of the VALUE => a plist that spells out the safe default is failed"
# ⛔ AND THE DUPLICATE RULE'S OWN MUTATION. `mut_gone` needs the rule's verdict TEXT to vanish; the
# duplicate rule's text is fatal only for T6 above, so its mutant deletes the count comparison itself.
mut_gone 6 '/if \[ "\${count_all:-0}" -gt 1 \]; then/,/^    fi$/d' "$T/a6" \
    "carries 2 KillMode= directives" \
    "drop the DUPLICATE rule => two directives stop being counted (the last-wins mode is still audited)"

printf '\n'
if [ "$fails" -ne 0 ]; then
    printf '%s assertion(s) FAILED\n' "$fails"
    exit 1
fi
printf 'all KillMode-audit arms PASS\n'
exit 0
