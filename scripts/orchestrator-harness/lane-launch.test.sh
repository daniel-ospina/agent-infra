#!/usr/bin/env bash
# lane-launch.test.sh — the launch record, the exit record, and the between-turns line (#4272).
#
# ⛔ WHAT THIS SUITE IS FOR. The invariant under test is not "the script writes some lines": it is
# *absence of a launch record means the lane never started*, in both directions. Before the change,
# a 0-byte artifact was produced by (at least) four different failures — the launcher dying before
# the loop executed, a `set -u` argv crash, an unwritable artifact whose turns ran anyway, and a
# session that never ran the command at all — and every one of them was byte-identical to "never
# launched". §1 of docs/ops/lane-launch-record.md records the reproduction; the cases below RE-RUN
# it, so a later "simplification" that drops the launch record turns its own case red.
#
# ⛔ NO NETWORK, NO MODEL, NO CELLS, NO `timeout` DEPENDENCY. Every "lane" here is a stub `pi` in
# $TMP (one that finishes, one that sleeps, one that does not exist); the loops are the real scripts.
# ⛔ AND IT NEVER TOUCHES A LIVE ARTIFACT: every path is under $TMP.
#
# ⛔ THE TWO "must not" CASES ARE HERE TOO, because the issue's §5 refusals are the easy way to lose
# this fix: (i) rc 1 and rc 124 must NOT become 0 — the honest exits stay honest; (ii) no liveness
# check, no `ps`-based answer to "did it start?" — the artifact alone answers it.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCH="$HERE/lane-launch.sh"
LOOP="$HERE/lane-loop.sh"
PASS=0; FAIL=0
ck() { # ck <name> <0|1>
  if [ "$2" -eq 0 ]; then printf '  ✅ %s\n' "$1"; PASS=$((PASS+1));
  else printf '  ❌ %s\n' "$1"; FAIL=$((FAIL+1)); fi
}
# cap <cmd…> — run it, capture stdout+stderr in $out and the status in $brc. ⛔ NOT `$(bash …)`: the
# main-worktree-guard refuses a nested script invocation inside a command substitution (#1484), and a
# suite the guard will not RUN is a suite CI reports as a failure. Measured: `$(bash "$LOOP")` → block.
CAPF=""
cap() { bash "$@" >"$TMP/.cap" 2>&1; brc=$?; out="$(cat "$TMP/.cap")"; }
# want <haystack> <needle> — substring membership as a FUNCTION: a `case` nested inside `$( )` closes
# the substitution at the first `)`, which is a real defect this repo has already paid for once.
want() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
# have <rc-wanted> <file> <line-substring> — the artifact-line assertion, used by nearly every case.
have() { [ -f "$2" ] && want "$(cat "$2")" "$3" && return 0; return 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
printf 'a brief\n' > "$TMP/b.md"

# ── the stubs ─────────────────────────────────────────────────────────────────────────────────────
# `pi` finishes a turn; a real lane's `pi` writes its own `LANE-DONE:` line into the artifact, so the
# stub is told where the artifact is through the environment the prompt names (ll2's own contract).
cat > "$TMP/bin/pi-done" <<'EOF'
#!/bin/bash
printf 'LANE-DONE: DONE\n' >> "${STUB_ARTIFACT:?}"
exit 0
EOF
cat > "$TMP/bin/pi-work" <<'EOF'
#!/bin/bash
echo "worked, no terminal marker"
exit 0
EOF
cat > "$TMP/bin/pi-slow" <<EOF
#!/bin/bash
echo \$\$ > "$TMP/pi.pid"
trap 'exit 143' TERM
sleep 30 &
wait \$!
EOF
chmod +x "$TMP/bin/pi-done" "$TMP/bin/pi-work" "$TMP/bin/pi-slow"

echo "==> lane-launch self-test ($HERE)"

# ── 0) the subjects exist, parse under BOTH shells, and refuse an unbounded invocation ───────────
[ -s "$LAUNCH" ]; ck "lane-launch.sh exists and is non-empty" $?
[ -s "$LOOP" ];   ck "lane-loop.sh exists and is non-empty" $?
bash -n "$LAUNCH"; ck "lane-launch.sh parses under bash" $?
bash -n "$LOOP";   ck "lane-loop.sh parses under bash" $?
sh -n "$LAUNCH";   ck "lane-launch.sh parses under POSIX sh (no arrays, no process substitution)" $?
sh -n "$LOOP";     ck "lane-loop.sh parses under POSIX sh" $?
# ⛔ NO ARGUMENT IS A REFUSAL, NOT A `$1: unbound variable` CRASH — measured cause (e) of #4272: the
# old loop exited 1 from `set -u` and wrote nothing, so the lane read as "never launched".
cap "$LOOP"
[ "$brc" = 2 ] && want "$out" "artifact path is required"; ck "lane-loop.sh with no argv refuses (2) and NAMES the artifact, instead of crashing on \$1" $?
cap "$LAUNCH"
[ "$brc" = 2 ] && want "$out" "artifact path is required"; ck "lane-launch.sh with no argv refuses (2) and names the artifact" $?
# An absent artifact means "never started", so an invocation that cannot write one must not run.
cap "$LOOP" "$TMP/b.md" ./rel/a.md 1 5
[ "$brc" = 2 ] && want "$out" "ABSOLUTE"; ck "a RELATIVE artifact path is refused (2) — absence must stay a verdict" $?

# ⛔ A LYING DEFAULT IS REFUSED: `seq 1 abc` runs no turn and the loop used to print
# `turns exhausted (abc)`; a budget of 0 means UNBOUNDED to tb_timeout. Neither is a lane outcome.
cap "$LOOP" "$TMP/b.md" "$TMP/a-badn.md" abc 10
[ "$brc" = 2 ] && want "$out" "max_turns must be a positive integer"; ck "a non-numeric max_turns refuses (2) instead of reporting 'turns exhausted (abc)'" $?
[ ! -e "$TMP/a-badn.md" ]; ck "…and writes NOTHING — an unlaunched lane leaves no artifact" $?
cap "$LOOP" "$TMP/b.md" "$TMP/a-badb.md" 2 0
[ "$brc" = 2 ] && have 0 "$TMP/a-badb.md" "a 0 budget means unbounded"; ck "a turn budget of 0 refuses (2) — an unbounded lane is not a lane outcome" $?
# ⛔ RANGE REFUSALS ARE RECORDED, NOT SILENT (review pass 1, P2): the range check sits AFTER the
# record write, so `LANE-LAUNCH` with no `LANE-LOOP-ENTER` keeps meaning A KILL and nothing else.
cap "$LOOP" "$TMP/b.md" "$TMP/a-r2.md" 0 10
[ "$brc" = 2 ]; ck "a numeric-but-unrunnable max_turns still refuses (2)" $?
have 0 "$TMP/a-r2.md" "LANE-LOOP-ENTER"; ck "…and the artifact CARRIES the entry line (so the missing-entry signature stays a kill signature)" $?
have 0 "$TMP/a-r2.md" "LANE-EXIT rc=2"; ck "…and LANE-EXIT rc=2" $?
# …and the LAUNCHER refuses a bad range BEFORE writing the record (the P2 finding, exactly).
cap "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-r3.md" --turns 0
[ "$brc" = 2 ] && want "$out" "--turns must be at least 1"; ck "the LAUNCHER refuses --turns 0 before writing any record" $?
[ ! -e "$TMP/a-r3.md" ]; ck "…so there is no LANE-LAUNCH-without-entry artifact for a bad argv" $?
cap "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-r4.md" --turn-budget 0
[ "$brc" = 2 ] && want "$out" "at least 1 second"; ck "the LAUNCHER refuses --turn-budget 0 (0 = unbounded) before writing any record" $?
[ ! -e "$TMP/a-r4.md" ]; ck "…and writes nothing" $?
# ⛔ THE LOG IS NOT THE ARTIFACT (review pass 1, P3): an unwritable `$A.log` used to make every turn
# report rc=1 and the lane claim "turns exhausted" without ever executing a turn.
mkdir -p "$TMP/a-log.md.log"
cap "$LOOP" "$TMP/b.md" "$TMP/a-log.md" 1 10
[ "$brc" = 2 ]; ck "an unwritable per-turn log refuses (2) instead of reporting 'turns exhausted'" $?
want "$(cat "$TMP/a-log.md")" "cannot write the per-turn log"; ck "…and names it" $?
! have 0 "$TMP/a-log.md" "turn 1 started"; ck "…with NO turn line — no turn was attempted" $?

# ── a) THE LAUNCH RECORD: written BEFORE any work, and the ONLY thing that separates (a) from
#       "never started". The loop here is a `sleep` stand-in, killed before it can write anything.
cat > "$TMP/loop-late.sh" <<'EOF'
#!/bin/bash
sleep 30
printf 'LANE-LOOP-ENTER should-not-appear\n' >> "$2"
EOF
chmod +x "$TMP/loop-late.sh"
bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-killed.md" --loop "$TMP/loop-late.sh" --turns 2 >/dev/null 2>&1 &
lpid=$!
# bound the wait on the RECORD, not on a sleep: the launcher writes it as its first act.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do have 0 "$TMP/a-killed.md" "LANE-LAUNCH v1" && break; sleep 0.1; done
kill -KILL "$lpid" 2>/dev/null; wait "$lpid" 2>/dev/null
have 0 "$TMP/a-killed.md" "LANE-LAUNCH v1"; ck "(a) a launcher killed before the loop still leaves LANE-LAUNCH — 'launched, never turned' is now sayable" $?
! have 0 "$TMP/a-killed.md" "LANE-LOOP-ENTER"; ck "(a) …and NO LANE-LOOP-ENTER — the two states are distinguishable" $?
[ "$(wc -c <"$TMP/a-killed.md")" -gt 0 ]; ck "(a) …so the artifact is NOT the 0 bytes it was before the fix" $?
# The record carries every field §3.1 asks the launcher to name.
rec="$(cat "$TMP/a-killed.md")"
( want "$rec" "host=" && want "$rec" "lane=" && want "$rec" "tag=" && want "$rec" "pid_class=" && want "$rec" "brief=$TMP/b.md" )
ck "(a) the record names lane, host, tag, pid-class and brief (§3.1)" $?
want "$rec" "brief_sha256=$(sha256sum "$TMP/b.md" | cut -d' ' -f1)"; ck "(a) the record pins the brief by CONTENT (sha256), not just by path" $?

# ⛔ A VERDICT WITH NO LINE BREAK BEFORE IT (review cycle 3, P2): the turn writes
# `…my reportLANE-DONE: DONE`, which no `^`-anchored match can see. Before the fix the loop spent every
# remaining turn and appended `LANE-DONE: PARTIAL / turns exhausted` UNDER the lane's own DONE — rc 1
# (it failed closed) but a FALSE verdict in the record, with the newest line winning.
cat > "$TMP/bin/pi-midline" <<'EOF'
#!/bin/bash
printf 'the report with no line breakLANE-DONE: DONE' >> "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-midline"
STUB_ARTIFACT="$TMP/a-mid.md" PI_BIN="$TMP/bin/pi-midline" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-mid.md" --turns 3 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "a MID-LINE verdict is honoured, not reported as 'turns exhausted' (rc 0)" $?
have 0 "$TMP/a-mid.md" "lane-record: the turn wrote its verdict without a line break"; ck "…the artifact SAYS the boundary was missing instead of hiding it" $?
[ "$(grep -cE '^LANE-DONE: DONE$' "$TMP/a-mid.md")" = 1 ]; ck "…and the verdict is re-asserted as a line an anchored reader can find" $?
! have 0 "$TMP/a-mid.md" "turns exhausted"; ck "…with NO contradictory 'turns exhausted' line under it" $?
# …and the same for a lane that stops itself (PARTIAL is terminal for the loop, as in ll2).
cat > "$TMP/bin/pi-midpartial" <<'EOF'
#!/bin/bash
printf 'stoppingLANE-DONE: PARTIAL' >> "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-midpartial"
STUB_ARTIFACT="$TMP/a-midp.md" PI_BIN="$TMP/bin/pi-midpartial" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-midp.md" --turns 3 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "a MID-LINE PARTIAL is honoured too (rc 0, the verdict was reached)" $?
! have 0 "$TMP/a-midp.md" "turns exhausted"; ck "…and not contradicted by a 'turns exhausted' tail" $?
# ⛔ THE NARROW READING (review cycle 4, P1): cycle 3's first attempt matched the token ANYWHERE in the
# last line, which MANUFACTURED verdicts out of prose — measured, `I cannot claim LANE-DONE: DONE because
# the tests fail` → rc 0 with an anchored `LANE-DONE: DONE`: a lane saying it did NOT finish recorded as
# finished. A false DONE is fail-OPEN, strictly worse than the false `turns exhausted` it replaced. The
# marker now has to TERMINATE the line; prose cannot match, and this arm fails if that stops holding.
cat > "$TMP/bin/pi-prose" <<'EOF'
#!/bin/bash
printf 'I cannot claim LANE-DONE: DONE because the tests fail' >> "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-prose"
STUB_ARTIFACT="$TMP/a-prose.md" PI_BIN="$TMP/bin/pi-prose" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-prose.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 1 ]; ck "PROSE that merely QUOTES a marker is NOT a verdict (rc 1, fails closed)" $?
! grep -qE '^LANE-DONE: DONE$' "$TMP/a-prose.md"; ck "…and no anchored verdict is manufactured from it" $?
have 0 "$TMP/a-prose.md" "turns exhausted"; ck "…the record says 'turns exhausted', which is true" $?
# ⛔ AND A SENTENCE THAT *ENDS* WITH A MARKER IS STILL NOT A VERDICT (review cycle 5, P2 #1). The suffix
# rule alone could not tell an ASSERTION from a QUOTATION, and this fleet writes ABOUT these markers
# constantly: `the last line should read: LANE-DONE: DONE` was adopted as a verdict (rc 0).
cat > "$TMP/bin/pi-quote" <<'EOF'
#!/bin/bash
printf '%s' "${STUB_TEXT:?}" >> "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-quote"
STUB_TEXT='the last line should read: LANE-DONE: DONE' STUB_ARTIFACT="$TMP/a-quote.md" PI_BIN="$TMP/bin/pi-quote" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-quote.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 1 ]; ck "a SENTENCE ending in a marker is not a verdict (whitespace before it ⇒ quoted, rc 1)" $?
[ "$(grep -cE '^LANE-DONE: DONE$' "$TMP/a-quote.md")" = 0 ]; ck "…and nothing is manufactured from it" $?
# ⛔ AND A QUOTED OR BACKTICKED MARKER IS STILL A QUOTATION (review cycle 6, P3): the glue test was
# "not preceded by whitespace", so a QUOTE or a BACKTICK before the marker slipped through — the same
# fail-OPEN class, one character away. Glue-to-a-WORD is the only shape a forgotten line break produces.
for q in 'the expected output is "LANE-DONE: DONE' 'a reader consumes `LANE-DONE: DONE'; do
  rm -f "$TMP/a-q2.md"
  STUB_TEXT="$q" STUB_ARTIFACT="$TMP/a-q2.md" PI_BIN="$TMP/bin/pi-quote" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-q2.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
  [ "$brc" = 1 ]; ck "a marker after a quote/backtick is a QUOTATION, not a verdict (rc 1)" $?
  [ "$(grep -cE '^LANE-DONE: DONE$' "$TMP/a-q2.md")" = 0 ]; ck "…and no verdict is manufactured from it" $?
done
# ⛔ AND AN UNWRITABLE ARTIFACT CANNOT BE EXITED 0 WITH NO ANCHORED VERDICT (review cycle 5, P2 #2).
# The predicate used to ask the bare mid-line reader, so on a read-only artifact (a permission change, a
# full disk) turns 2 and 3 exited 0 carrying ZERO anchored verdicts — while the single-turn path happened
# to fail closed. The arm is now the VERIFIED repair, so the answer is the same at every turn count.
cat > "$TMP/bin/pi-ro" <<'EOF'
#!/bin/bash
printf 'worked; my reportLANE-DONE: DONE' >> "${STUB_ARTIFACT:?}"
chmod a-w "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-ro"
for n in 1 2 3; do
  rm -f "$TMP/a-ro$n.md"
  STUB_ARTIFACT="$TMP/a-ro$n.md" PI_BIN="$TMP/bin/pi-ro" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-ro$n.md" --turns "$n" --turn-budget 20 >/dev/null 2>&1; brc=$?
  chmod u+w "$TMP/a-ro$n.md" 2>/dev/null || true
  [ "$brc" = 1 ]; ck "an UNWRITABLE artifact cannot exit 0 with no anchored verdict (turns=$n, rc 1)" $?
  # NB: `grep -c` prints `0` AND exits 1 when nothing matches, so a `|| echo 0` fallback would capture
  # "0\n0" and fail exactly on the intended behaviour (caught by the verification gate, not by me).
  [ "$(grep -cE '^LANE-DONE: DONE$' "$TMP/a-ro$n.md")" = 0 ]; ck "…and no verdict was claimed it could not write (turns=$n)" $?
done
# ⛔ AND THE MID-LINE ARM IS SCOPED TO THIS LAUNCH (review cycle 4, P2): a turn that rewrites the
# artifact back to a SHORTER pre-launch state leaves a pre-launch line ending `prior reportLANE-DONE: DONE`
# as the last line. Adopting it would re-open the cycle-2 class along the mid-line path.
mkdir -p "$TMP/scoped"; python3 - "$TMP/scoped/a.md" <<'PYEOF'
import sys
open(sys.argv[1],'wb').write(b'x'*1900 + b'\nprior reportLANE-DONE: DONE')
PYEOF
PRE="$(wc -c <"$TMP/scoped/a.md" | tr -d ' ')"
cat > "$TMP/bin/pi-truncate" <<'EOF'
#!/bin/bash
head -c "${STUB_PRE:?}" "${STUB_ARTIFACT:?}" > "$STUB_ARTIFACT.t" 2>/dev/null; mv "$STUB_ARTIFACT.t" "$STUB_ARTIFACT"
exit 0
EOF
chmod +x "$TMP/bin/pi-truncate"
STUB_PRE="$PRE" STUB_ARTIFACT="$TMP/scoped/a.md" PI_BIN="$TMP/bin/pi-truncate" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/scoped/a.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 1 ]; ck "a PRE-LAUNCH mid-line verdict restored by a rewrite is NOT this launch's (rc 1)" $?

# ── b) NO RECORD AT ALL = NEVER STARTED, and that is not a claim about the process table.
#    A launch whose record cannot be written must REFUSE rather than run unsupervised (cause (f)).
: > "$TMP/blocker"
bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/blocker/a.md" --turns 1 >/dev/null 2>&1; brc=$?
[ "$brc" = 2 ]; ck "(f) an UNWRITABLE artifact refuses (2) instead of running turns into a void" $?
cap "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/blocker/a.md" --turns 1
want "$out" "cannot write the launch record"; ck "(f) …and says why, naming the artifact" $?

# ── c) THE TURN RECORD AND THE HONEST EXITS (unchanged vocabulary, new observability) ─────────────
STUB_ARTIFACT="$TMP/a-done.md" PI_BIN="$TMP/bin/pi-done" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-done.md" --turns 3 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "a lane that reaches a terminal marker exits 0" $?
have 0 "$TMP/a-done.md" "LANE-DONE: DONE"; ck "…its verdict line is the one ll2 always wrote" $?
have 0 "$TMP/a-done.md" "LANE-EXIT rc=0"; ck "…and LANE-EXIT rc=0 makes the exit status observable in the artifact (§3.2)" $?
want "$(cat "$TMP/a-done.md")" "LANE-LOOP-ENTER"; ck "…with LANE-LOOP-ENTER before the first turn (the entered/never-turned boundary)" $?

# rc 1 — turns exhausted. ⛔ MUST NOT become 0 (§5 refusal 2).
PI_BIN="$TMP/bin/pi-work" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-1.md" --turns 2 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 1 ]; ck "turns exhausted still exits 1 (it must NEVER become 0)" $?
have 0 "$TMP/a-1.md" "LANE-EXIT rc=1"; ck "…and the artifact now carries that rc" $?
have 0 "$TMP/a-1.md" "lane-state between-turns"; ck "…and a between-turns LINE, so 'alive between turns' needs no pid probe (§3.3)" $?
have 0 "$TMP/a-1.md" "last_turn=1 last_rc=0 next_turn=2"; ck "…which names the turn that ended, its rc, and the one about to start" $?
[ "$(grep -c 'lane-state between-turns' "$TMP/a-1.md")" = 1 ]; ck "…exactly one between-turns line per gap (turn 1 has no predecessor)" $?

# rc 124 — every turn timed out. ⛔ MUST NOT become 0 (§5 refusal 2).
PI_BIN="$TMP/bin/pi-slow" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-124.md" --turns 1 --turn-budget 1 >/dev/null 2>&1; brc=$?
[ "$brc" = 124 ]; ck "every turn timed out still exits 124 (it must NEVER become 0)" $?
have 0 "$TMP/a-124.md" "LANE-EXIT rc=124"; ck "…and the artifact now carries that rc" $?
have 0 "$TMP/a-124.md" "turn 1 TIMED OUT after 1s (rc=124)"; ck "…beside ll2's own TIMED OUT line (the vocabulary is unchanged)" $?

# rc 127 — the turn could not be executed at all.
PI_BIN="$TMP/no-such-pi" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-127.md" --turns 2 --turn-budget 10 >/dev/null 2>&1; brc=$?
[ "$brc" = 127 ]; ck "a missing binary still exits 127" $?
have 0 "$TMP/a-127.md" "LANE-EXIT rc=127"; ck "…and the artifact carries it" $?
want "$(cat "$TMP/a-127.md")" "pi=$TMP/no-such-pi"; ck "…and the RESOLVED binary is named in the record, so an ambient PI_BIN cannot swap it silently" $?

# ⛔ THE macOS ARM, MEASURED (the #2046 shape): `timeout` does not exist there, so bound via the
# shipped internal watchdog and prove the SAME contract holds — a 1 s budget still ends a 30 s turn
# with 124, and the record says which mechanism armed it. Without this case a Linux-green suite says
# nothing about the host the harness actually runs on.
TB_TIMEOUT_FORCE_INTERNAL=1 PI_BIN="$TMP/bin/pi-slow" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-int.md" --turns 1 --turn-budget 1 >/dev/null 2>&1; brc=$?
[ "$brc" = 124 ]; ck "with NO timeout(1) (the macOS arm) a 1s budget still ends a 30s turn with 124" $?
have 0 "$TMP/a-int.md" "bound=internal"; ck "…and the record names the mechanism that armed it (bound=internal)" $?
have 0 "$TMP/a-int.md" "LANE-EXIT rc=124"; ck "…and LANE-EXIT rc=124 (same contract, different primitive)" $?

# ── d) THE (c) FAILURE MODE IS NAMED, NOT A WASTED TURN: a brief that is not readable on the box.
bash "$LAUNCH" --brief "$TMP/NO-SUCH-BRIEF.md" --artifact "$TMP/a-c.md" --turns 2 >/dev/null 2>&1; brc=$?
[ "$brc" = 2 ]; ck "an unreadable brief refuses (2) BEFORE any turn is spent" $?
have 0 "$TMP/a-c.md" "brief_state=missing"; ck "…the record says brief_state=missing (the (c) cause, named in the artifact)" $?
have 0 "$TMP/a-c.md" "LANE-DONE: BLOCKED"; ck "…with a BLOCKED verdict a supervisor already understands" $?
! have 0 "$TMP/a-c.md" "turn 1 started"; ck "…and NO turn line — the lane did not burn a bounded turn to discover it" $?
have 0 "$TMP/a-c.md" "LANE-EXIT rc=2"; ck "…and LANE-EXIT rc=2" $?

# ── e) THE PREMISE CHECK IS UNCHANGED: a refusal is an ANSWER (exit 0 + BLOCKED), not a failure.
mkdir -p "$TMP/ghbin"
cat > "$TMP/ghbin/gh" <<'EOF'
#!/bin/bash
echo CLOSED
EOF
chmod +x "$TMP/ghbin/gh"
PATH="$TMP/ghbin:$PATH" PREMISE_CHECK=1 ISSUE=99999 PI_BIN="$TMP/bin/pi-done" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-premise.md" --turns 2 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "a premise refusal still exits 0 (ll2's own contract: a refusal is an answer)" $?
have 0 "$TMP/a-premise.md" "refused: issue #99999 state=CLOSED"; ck "…and says which premise refused" $?
! have 0 "$TMP/a-premise.md" "turn 1 started"; ck "…without burning a turn" $?
have 0 "$TMP/a-premise.md" "LANE-EXIT rc=0"; ck "…and the recorded rc matches the real one" $?

# ── f) A SIGNALLED LOOP LEAVES A TERMINAL RECORD WITH THE SIGNAL CODE (§3.2, both directions).
PI_BIN="$TMP/bin/pi-slow" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-term.md" --turns 2 --turn-budget 60 >/dev/null 2>&1 &
tpid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do have 0 "$TMP/a-term.md" "turn 1 started" && break; sleep 0.1; done
# ⛔ BY PID, NEVER BY GROUP: a background job here shares THIS suite's process group, so
# `kill -- -PGID` would TERM the suite (measured: the first draft died rc=143 with no output).
# The turn's own child must be TERMed too, or bash defers the trap until the foreground command ends.
kill -TERM "$tpid" "$(cat "$TMP/pi.pid" 2>/dev/null || echo 0)" 2>/dev/null
wait "$tpid" 2>/dev/null
have 0 "$TMP/a-term.md" "LANE-SIGNAL name=SIGTERM"; ck "a signalled loop names the signal in the artifact" $?
have 0 "$TMP/a-term.md" "LANE-EXIT rc=143"; ck "…and records the 143 it really returned (a non-terminal exit is not dressed as 0)" $?

# ── g) --dry-run WRITES NOTHING: a rehearsal must not be mistakable for a launch.
bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-dry.md" --dry-run >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "--dry-run exits 0" $?
[ ! -e "$TMP/a-dry.md" ]; ck "--dry-run creates NO artifact (so it cannot be read as a launch)" $?
cap "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-dry.md" --dry-run
want "$out" "LANE-LAUNCH v1" && want "$out" "would exec:"; ck "--dry-run prints the record it WOULD write and the exact command" $?

# ── h) THE INVARIANT ITSELF, both directions, on the real scripts.
#   Forward: a lane that started always leaves a record. Backward: no record ⇒ it never started.
#   The backward direction is only true because the launcher's FIRST act is the record and its write
#   is VERIFIED — so the assertion is that a failing record write stops the launch, which (b) above
#   measured. Here: every artifact the launcher produced carries LANE-LAUNCH before anything else.
for f in "$TMP"/a-done.md "$TMP"/a-1.md "$TMP"/a-124.md "$TMP"/a-127.md "$TMP"/a-c.md "$TMP"/a-premise.md; do
  [ "$(head -1 "$f" | cut -d' ' -f1)" = "LANE-LAUNCH" ] || { FAIL=$((FAIL+1)); printf '  ❌ %s does not BEGIN with the launch record\n' "$f"; }
done
ck "every launched artifact BEGINS with LANE-LAUNCH (first act, before any work)" $?
#   …and the loop, when driven directly (no launcher), still writes LANE-LOOP-ENTER before any turn,
#   so "entered, never turned" is answerable even without the launcher.
PI_BIN="$TMP/bin/pi-done" STUB_ARTIFACT="$TMP/a-direct.md" bash "$LOOP" "$TMP/b.md" "$TMP/a-direct.md" 2 10 >/dev/null 2>&1
have 0 "$TMP/a-direct.md" "LANE-LOOP-ENTER"; ck "a DIRECT loop invocation still writes LANE-LOOP-ENTER (the invariant does not depend on the launcher)" $?
want "$(head -1 "$TMP/a-direct.md")" "LANE-LOOP-ENTER"; ck "…as its FIRST line, before the first turn" $?

# ── h2) THE RECORD SURVIVES A TURN THAT REWRITES THE ARTIFACT (#4272's own prompt invites it).
#   "Keep $A updated" is what the loop tells the turn, and a model that answers with a write-style
#   rewrite of its report TRUNCATES the file — erasing LANE-LAUNCH and LANE-LOOP-ENTER. Measured
#   before the guard: a 2-turn lane left `LANE-LAUNCH=0 LANE-LOOP-ENTER=0` beside `LANE-EXIT rc=1`,
#   i.e. the state table's "never started" verdict for a lane that ran every turn. Wired to the
#   STUB, not to the model: the stub truncates exactly as a `write` tool does.
cat > "$TMP/bin/pi-trunc" <<'EOF'
#!/bin/bash
printf '# lane report\n\n- step 1 done\n' > "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-trunc"
STUB_ARTIFACT="$TMP/a-trunc.md" PI_BIN="$TMP/bin/pi-trunc" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-trunc.md" --turns 2 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 1 ]; ck "a turn that REWRITES the artifact still ends with the honest rc=1" $?
have 0 "$TMP/a-trunc.md" "LANE-LAUNCH v1"; ck "…LANE-LAUNCH is re-asserted, so the state table cannot read 'never started'" $?
have 0 "$TMP/a-trunc.md" "LANE-LOOP-ENTER"; ck "…LANE-LOOP-ENTER too (the entered/never-entered boundary survives the rewrite)" $?
have 0 "$TMP/a-trunc.md" "turn 2 started"; ck "…and the live turn's heartbeat, so a turn is still visible in the recovered record" $?
have 0 "$TMP/a-trunc.md" "lane-record: the artifact lost its launch,enter,turn line(s) (turn 2 rewrote it"; ck "…with ONE note NAMING what was actually lost (review, P2: the note used to claim launch/enter even when only a heartbeat went missing)" $?
[ "$(grep -c '^LANE-LAUNCH v1' "$TMP/a-trunc.md")" = 1 ]; ck "…exactly one LANE-LAUNCH — the recovery does not duplicate the record" $?
# non-vacuity: a lane whose turns do NOT rewrite must never carry the recovery note.
[ "$(grep -c '^lane-record:' "$TMP/a-1.md")" = 0 ]; ck "…and a normal lane carries NO recovery note (the guard is not firing always)" $?

# ── h3) A VERDICT ON THE LAST TURN IS NOT "TURNS EXHAUSTED" (review P1). The loop used to check for a
#   terminal marker ONLY at the top of an iteration, so `--turns 1` + a turning stub that ends
#   `LANE-DONE: DONE` exited 1 and wrote `LANE-DONE: PARTIAL / turns exhausted (1) without a terminal
#   marker` two lines under its own DONE. Measured before the fix: rc=1 with `LANE-DONE: DONE` present.
STUB_ARTIFACT="$TMP/a-one.md" PI_BIN="$TMP/bin/pi-done" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-one.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "a terminal marker reached on the LAST turn exits 0 (not 1)" $?
! have 0 "$TMP/a-one.md" "turns exhausted"; ck "…and the record does NOT claim 'turns exhausted without a terminal marker' under its own DONE" $?
[ "$(grep -c '^LANE-DONE: PARTIAL' "$TMP/a-one.md")" = 0 ]; ck "…so the artifact never carries two contradictory verdicts" $?

# ── h4) A RELAUNCH ON THE SAME ARTIFACT IS NOT "SUCCESS WITHOUT A TURN" (review P1). The launcher
#   APPENDS by design, so the previous run's `LANE-DONE`/`LANE-EXIT` are still in the file; a whole-file
#   grep then returned 0 having run ZERO turns and stacked `LANE-EXIT rc=0` under the older `rc=1`.
#   Measured before the fix: run1 rc=1, run2 rc=0 with `turns started in total: 1`.
printf '#!/bin/bash\nexit 0\n' > "$TMP/bin/pi-noop"; chmod +x "$TMP/bin/pi-noop"
STUB_ARTIFACT="$TMP/a-re.md" PI_BIN="$TMP/bin/pi-work" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-re.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 1 ]; ck "(h4 setup) run 1 on a fresh artifact ends rc=1 (turns exhausted)" $?
printf 'LANE-DONE: DONE\n' >> "$TMP/a-re.md"   # a leftover terminal verdict from an earlier incarnation
PRE="$(grep -c '^turn .* started' "$TMP/a-re.md")"
PI_BIN="$TMP/bin/pi-noop" bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-re.md" --turns 2 --turn-budget 20 >/dev/null 2>&1; brc=$?
POST="$(grep -c '^turn .* started' "$TMP/a-re.md")"
[ "$brc" = 1 ]; ck "a relaunch is NOT decided by the PREVIOUS run's terminal marker (rc stays honest)" $?
[ "$((POST - PRE))" = 2 ]; ck "…because it actually RAN its turns instead of exiting on a stale verdict" $?
[ "$(grep -c '^LANE-EXIT rc=0' "$TMP/a-re.md")" = 0 ]; ck "…so no false LANE-EXIT rc=0 is stacked under an older rc=1" $?

# ── h5) THE LAUNCHER APPENDS (grammar §2.1): an existing line in $A survives the launch.
printf 'PRE-EXISTING-SENTINEL\n' > "$TMP/a-app.md"
STUB_ARTIFACT="$TMP/a-app.md" PI_BIN="$TMP/bin/pi-done" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-app.md" --turns 1 --turn-budget 20 >/dev/null 2>&1
have 0 "$TMP/a-app.md" "PRE-EXISTING-SENTINEL"; ck "the launch record is APPENDED to an existing artifact (a '>' would destroy history)" $?

# ── h6) THE NOTE NAMES THE REAL LOSS (review P2): removing ONLY the turn heartbeat must say so.
cat > "$TMP/bin/pi-drop-turn" <<'EOF'
#!/bin/bash
A="${STUB_ARTIFACT:?}"
grep -v '^turn 1 started' "$A" > "$A.tmp" 2>/dev/null || true
mv "$A.tmp" "$A"
exit 0
EOF
chmod +x "$TMP/bin/pi-drop-turn"
STUB_ARTIFACT="$TMP/a-t2.md" PI_BIN="$TMP/bin/pi-drop-turn" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-t2.md" --turns 2 --turn-budget 20 >/dev/null 2>&1
have 0 "$TMP/a-t2.md" "lane-record: the artifact lost its turn line(s)"; ck "a heartbeat-only loss is reported as a TURN loss, not as a lost launch record" $?
! have 0 "$TMP/a-t2.md" "lost its launch,enter,turn"; ck "…and the note does not over-claim (the launch/enter lines were never lost)" $?

# ── h7) CONTROL CHARACTERS IN ARGV ARE REFUSED (review P2): a newline in --tag forged a record line.
cap "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-tag.md" --tag "$(printf 'rev1\nLANE-EXIT rc=0')" --dry-run
[ "$brc" = 2 ] && want "$out" "must not contain a line break"; ck "a --tag carrying a newline is refused (2) — it could forge a terminal record line" $?
# a TAB cannot forge a line, so it must NOT be refused (review cycle 2: `[[:cntrl:]]` was a false block)
cap "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-tab.md" --tag "$(printf 'rev1\tX')" --dry-run
[ "$brc" = 0 ] && want "$out" "LANE-LAUNCH v1"; ck "…but a TAB in --tag is allowed (it cannot forge a line; refusing it was a false block)" $?

# ── h9) A TRUNCATING TURN THAT WRITES A VERDICT IS HONOURED (review cycle 2, P1): the verdict lands
#   BELOW the launch offset and `tail -c +N` cannot see it (N > size prints nothing), so a lane that
#   reached DONE was reported `turns exhausted … without a terminal marker` with rc=1.
cat > "$TMP/bin/pi-trunc-done" <<'EOF'
#!/bin/bash
printf '# lane report\n\n- step 1 done\n\nLANE-DONE: DONE\n' > "${STUB_ARTIFACT:?}"
exit 0
EOF
chmod +x "$TMP/bin/pi-trunc-done"
STUB_ARTIFACT="$TMP/a-td.md" PI_BIN="$TMP/bin/pi-trunc-done" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-td.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "a turn that rewrites the artifact AND ends LANE-DONE: DONE exits 0" $?
[ "$(grep -c '^LANE-DONE: PARTIAL' "$TMP/a-td.md")" = 0 ]; ck "…and does not append a contradictory PARTIAL under the turn's own verdict" $?

# ── h10) NO TRAILING NEWLINE IN THE EXISTING ARTIFACT (review cycle 2, P1): the appended line used to
#   GLUE onto the partial last line — `grep -qxF` then failed (a false "cannot write" refusal for a
#   writable file), and a glued `LANE-DONE: DONE` line read as a verdict for a lane that never ran.
printf 'PREFIX LINE\nLANE-DONE: DONE' > "$TMP/a-nl.md"     # deliberately no final \n
STUB_ARTIFACT="$TMP/a-nl.md" PI_BIN="$TMP/bin/pi-trunc-done" \
  bash "$LAUNCH" --brief "$TMP/b.md" --artifact "$TMP/a-nl.md" --turns 1 --turn-budget 20 >/dev/null 2>&1; brc=$?
[ "$brc" = 0 ]; ck "an artifact whose last line has NO trailing newline still launches (the boundary is restored)" $?
[ "$(grep -c '^LANE-LAUNCH v1 ' "$TMP/a-nl.md")" = 1 ]; ck "…and its LANE-LAUNCH is a whole line, not glued to the previous one" $?
[ "$(grep -c '^turn 1 started' "$TMP/a-nl.md")" = 1 ]; ck "…and the loop's own heartbeat is anchored too" $?
[ ! -e "$TMP/a-tag.md" ]; ck "…and nothing is written (a refused launch leaves no artifact)" $?

# ── h8) rc=126 (found, not executable) is 'could not be executed', not 'turns exhausted'.
printf 'not exec\n' > "$TMP/bin/notexec"; chmod -x "$TMP/bin/notexec"
PI_BIN="$TMP/bin/notexec" bash "$LOOP" "$TMP/b.md" "$TMP/a-126.md" 2 10 >/dev/null 2>&1; brc=$?
[ "$brc" = 126 ]; ck "a non-executable PI_BIN exits 126 (it never became a lane outcome)" $?
have 0 "$TMP/a-126.md" "LANE-DONE: BLOCKED"; ck "…and says BLOCKED with the reason, instead of 'turns exhausted'" $?
! have 0 "$TMP/a-126.md" "turns exhausted"; ck "…never claiming turns it could not spend" $?

# ── i) THE FIX IS THE RECORD, NOT A REPORTER (§5 refusal 1 and 3).
#   Nothing here may add a liveness check or ask the process table whether a lane is alive. The one
#   `ps` in the launcher classifies its OWN pid for the record; it must not become a reader.
bad="$(grep -nE '\bps -eo\b|pgrep|pkill|killall' "$LOOP" || true)"
[ -z "$bad" ]; ck "the LOOP consults no process table at all (§5 refusal 3)" $?
pshits="$(grep -cE 'ps -o pgid= -p "\$\$"' "$LAUNCH")"
[ "$pshits" = 1 ] && [ "$(grep -cE '\bps ' "$LAUNCH")" = 1 ]; ck "the launcher's only ps call classifies its OWN pid (no reader-side liveness check)" $?
#   §5 refusal 4: the budget/retry shape is ll2's — one bounded turn per iteration, TURN_BUDGET as
#   the only bound. A mutant that dropped the bound would leave a 30 s turn unbounded; assert the
#   shape instead of the prose.
want "$(cat "$LOOP")" 'tb_timeout "$TURN_BUDGET" "$PI_BIN" -p'; ck "the turn is still wrapped in a \$TURN_BUDGET bound (§5 refusal 4: budget semantics untouched)" $?
want "$(head -1 "$TMP/a-1.md")" "LANE-LAUNCH"; ck "…and the record says WHICH mechanism bounded the turns (bounded.sh's own contract)" $?
want "$(cat "$TMP/a-1.md")" "bound=timeout"; ck "…recorded as bound=<kind> in LANE-LOOP-ENTER (timeout/gtimeout/internal)" $?

echo
if [ "$FAIL" -eq 0 ]; then printf 'lane-launch: %s passed, 0 failed\n' "$PASS"; exit 0; fi
printf 'lane-launch: %s passed, %s FAILED\n' "$PASS" "$FAIL"; exit 1
