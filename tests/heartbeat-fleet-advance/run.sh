#!/usr/bin/env bash
# tests/heartbeat-fleet-advance/run.sh — #1991: the beat must carry the FLEET ADVANCE
# standing order, not merely state.
#
# THE DEFECT (why this exists)
# ----------------------------
#   The heartbeat every orchestrator lane receives carried ROLE, MAP and PRIORITY — three
#   reminders about how to behave — and no instruction to ADVANCE anything. Measured
#   2026-10-18 before the clause was added: 12 open non-draft PRs, 8 of them closing a
#   P0/P1 issue, ALL 8 blocked, `merged_24h` unmoved for over an hour — and every beat in
#   that window read as a healthy fleet. A lane could read a beat, write a paragraph about
#   load and lanes, dispatch nothing, and the beat did not say that was wrong.
#
#   The fix is one unconditional clause in `scripts/orchestrator-heartbeat.sh` beside the
#   ROLE/MAP/PRIORITY reminders (the block the agent already reads), and it must ride the
#   SHORT FORM too: a quiet beat — no alerts, nothing actionable — is exactly when the
#   order is needed, and the short form is what a quiet beat actually receives.
#
# ── HOW THIS SUITE IS BUILT (read before changing it) ────────────────────────────────
#   Twelve review rounds produced the same finding in different clothes: an assertion that
#   pins a LOWER BOUND ("the four sentences are present") cannot fail on text that is ADDED,
#   and one that pins a SAMPLE of the state space ("the quiet beat with an empty fleet")
#   cannot fail on an edit keyed on a state it never visits. So this suite pins EXACTNESS and
#   EXACTNESS-PER-STATE, and it declares the threats it covers — a declared surface is a boundary a
#   reviewer can test against, while "we fixed what the last round found" is an open-ended chase.
#
#   ⛔ DECLARED THREAT SURFACE (each covered by a test below; residuals are named at the end):
#     T1  the order is ABSENT from a delivered beat (deleted, or dropped in one state);
#     T2  the order is GATED — composed for some inputs and not others (an `if` around an append,
#         around the send, or around a body literal);
#     T3  the order is REWORDED or SOFTENED in place, including an equal-length substitution in
#         prose no other assertion reads (hence goldens, not lengths);
#     T4  the order is REWRITTEN ON ITS WAY OUT (a read of $MSG that filters, slices or substitutes);
#     T5  a body is ADDED TO after the order (a clause appended behind the closing sentence);
#     T6  the egress changes: ANOTHER send (any spelling, any branch), a different payload, or a
#         third statement that delivers after the beat;
#     T7  the framing goes ("an ORDER, not a report") so the beat reads as a status report.
#
#   Covering them:
#     * the four order sentences are FIXED in this file (never read from the script under
#       test — an expectation taken from the artifact cannot fail on it), and the shipped
#       FA1..FA4 must EQUAL them;
#     * both composed bodies are pinned to their exact documented text, so nothing can be
#       added to, reordered in, or reworded in either one;
#     * the delivered beat is pinned BY GOLDEN (a byte-for-byte file) in SIXTEEN states covering
#       every branch that COMPOSES the message: no lanes / one working lane / working+waiting-child /
#       a 6-lane fleet (the ordinary size — nothing else visited 5-11, so a gate keyed on that band was
#       invisible) / a 12-lane fleet / a 26-lane fleet at the TOP of the range this script records /
#       idle capacity /
#       alert+capacity / dead panes / no live pi record / a routed question / an alerting lane / a
#       merge-queue bottleneck / an objective at risk / a WARM fleet with a verdict already reported
#       inside the hour (the only state that reaches N_KNOWN>=2 — every other state is a cold tick),
#       and a state where the PRIMARY send returns non-zero so the recovery egress executes.
#       Each must carry the four sentences exactly once. NOT covered, and said rather than implied:
#       gates that send NOTHING (kill file, no registry, PULSE_MIN, DRY, the liveness and idle
#       guards, and the single-instance lock below) and the TRIAGE_*/RL families, whose fixture
#       inputs are permanently empty here.
#       ⛔ THE SINGLE-INSTANCE LOCK IS ONE OF THOSE GATES, AND IT IS NAMED HERE BECAUSE IT IS NEW.
#       agent-infra#2890 (`5ae03cea`, 2026-10-27) put a `$STATE/heartbeat.lock` claim above the
#       whole pass, so a tick that loses the race now sends NOTHING at all. That is the feature,
#       in the same class as the kill file and PULSE_MIN — not a defect this suite must catch —
#       and it is covered by its own suite (`scripts/orchestrator-harness/heartbeat-lock.test.sh`,
#       37 assertions). What this suite still guarantees about it is the property that matters for
#       the order: the lock adds NO `send` token, no MSG read, and no block depth at the send or at
#       the last MSG= statement (all pinned below, and all unmoved by that commit), so it cannot be
#       used to compose or gate the order *within* a beat that does run.
#     * ordering is checked where the comment claims it: in the capacity state the order is
#       immediately followed by the CAPACITY clause, and in the plain pulse states the order
#       is the LAST thing in the beat;
#     * a coarse static lint counts statements that touch the order or MSG. It catches a NEW
#       statement (an added append, an `eval`, a `printf -v MSG`); it says nothing about text
#       added inside an existing literal — that is the goldens' job. The lint is labelled as a
#       lint on purpose: two rounds were spent on a count that claimed to prove more than a
#       count can.
#     * the ORDER IS NOT APPENDED, IT IS EMBEDDED IN THE TWO BODY LITERALS. Review measured a
#       two-line edit that wrapped each append in an `if` (block keywords on their own lines),
#       changed no count, tripped no visited state and dropped the order in the fleet's normal
#       state. There is no append OF THE ORDER left to wrap (the seven MSG appends that remain add
#       other clauses; `${FLEETADV}` rides the PRIORITY append and `${FLEETADV_SHORT}` the short-form
#       literal): to condition it now you must edit a body literal, strip it back out with a new
#       statement (an added line changes the executable-line count), or rewrite the message on its way
#       out — and THE EGRESS IS PINNED: the two `cmux send` statements (the message, and the recovery
#       `'\n'`) in their exact shipped forms and positions, no slicing or substitution of $MSG, the
#       block depth at the send and at the last MSG= statement each pinned to its shipped constant, the
#       block-keyword lines hashed, and the EXECUTED send count asserted per state.
#     * a mutant of the shipped script must LOSE the clause through the same driver, so a
#       driver that never reached the fragment cannot report a permanent green.
#
#   ⛔ EXECUTION, NOT SPELLING. A static count sees how a send is WRITTEN; the cmux stub reports every
#   invocation through an INHERITED FD (an unlinked fifo — no path to find, append-only so it can only
#   fail closed), and each state asserts how many sends the tick actually MADE (2 on verified states — payload + Enter via `cmux_payload.py` — 1 on `missinglib`, and 2 on `rcfail`).
#   Review defeated a substring count with `"$_cx" send` and with `cmux  send` inside a backgrounded
#   brace group, both green — those are now a red twice over (the token `send` appears on six
#   comment-stripped lines and exactly two of them spawn `cmux`; and the executed count is pinned).
#
#   ⛔ RESIDUALS, NAMED (not claimed as covered): (a) the tick's REACHABILITY of the send under an
#   input no state visits — a guard keyed on an unmodelled input can still silence the beat; (b) WHICH
#   PANE the beat is typed into (`ORCH_WS` / `ORCH_SURFACE` — the fixture's fake pane reports the
#   script's own values, so a destination change is self-consistent); (c) an edit that alters text
#   outside every clause the beats carry; (d) a background job that outlives the tick by more than the
#   recorder's grace window (the recorder reads the invocation log immediately after exit). Each is
#   outside what a fixture can prove; (a) is bounded by the sixteen visited states, not closed.
#   ⛔ THE EXPECTED SENTENCES AND THE EXPECTED LENGTHS ARE FIXED STRINGS IN THIS FILE. The
#   canonical order is restated from issue #1991 deliberately: changing what the beat orders
#   means changing this file too, which is the review the owner's instruction should get.
#   ⛔ THE LENGTHS ARE BYTES. `${#x}` counts characters in a UTF-8 locale and bytes in the C
#   locale, and the order text carries exactly the characters that differ (⛔, —), so the
#   locale is pinned below and every number here means bytes.
#
# Run: bash tests/heartbeat-fleet-advance/run.sh
set -uo pipefail
export LC_ALL=C LANG=C

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HB="${HB_OVERRIDE:-$ROOT/scripts/orchestrator-heartbeat.sh}"

SUT="$HB"          # the script under test; §6 repoints it at a mutant
checks=0; failures=0
pass(){ checks=$((checks + 1)); echo "  ok   $1"; }
fail(){ checks=$((checks + 1)); failures=$((failures + 1)); echo "  FAIL $1"; }
# ⛔ A SUBSTRING TEST THAT IS NOT THE SIGPIPE IDIOM (#841/#864): a `printf … | grep -q` here
# would race under pipefail and can take the `else` branch — reporting PASS on a WITHHOLDING
# assertion, i.e. exactly backwards. Case globs have no upstream writer to race with.
# `hasi` lowercases the HAYSTACK only, so every needle passed to it must be lowercase.
# ⛔ AN EMPTY NEEDLE MATCHES EVERYTHING: `case "x" in *""*)` is true, so an undefined or empty
# expectation passes silently (measured: an unbound `_elab_expected` produced one unconditional "ok"
# and a green suite). Refuse it instead — under `set -u` an unbound variable makes the command
# substitution fail, and the empty result used to sail through.
hasi(){ [ -n "${2:-}" ] || return 1; case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
# `count_of` — how many times a needle occurs. Not a quiet grep: `grep -o` writes to the pipe,
# so there is no SIGPIPE race under `pipefail`, and an exact count is what makes "the order
# appears twice" (a duplicate append inflating every beat) a red instead of a pass.
count_of(){ [ -n "${2:-}" ] || { echo 0; return 0; }
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | grep -o -F "$2" | wc -l | tr -d ' '; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

echo "0. the clause under test is the SHIPPED one"
if [ ! -f "$HB" ]; then
  echo "❌ heartbeat-fleet-advance suite: $HB not found"; exit 1
fi
# `text_of` returns an assignment's VALUE from the shipped script. It feeds the FORMATION
# checks, the "defined exactly once" check and the rendered-length ceiling — it is NEVER the
# source of the CONTENT expectation, which is the fixed `ORDER` array below.
text_of(){ sed -n "s/^$1=\"\\(.*\\)\"$/\\1/p" "$HB" | head -1; }
for _v in FA1 FA2 FA3 FA4 FLEETADV FLEETADV_SHORT; do
  case "$(sed -n "s/^$_v=\"\\(.*\\)\"$/\\1/p" "$HB" | wc -l | tr -d ' ')" in
    1) pass "$_v is defined exactly once" ;;
    *) fail "$_v must be defined exactly once (found $(sed -n "s/^$_v=\".*\$/X/p" "$HB" | wc -l | tr -d ' ')) — two copies diverge" ;;
  esac
done
# ── a coarse statement lint (see the header: a lint, not a proof) ─────────────────────
# ⛔ THE COMMENT STRIP REMOVES FULL-LINE COMMENTS ONLY. `sed 's/#.*//'` truncates at the first
# `#` anywhere, and this file legitimately expands `${QUEUE#QUEUE: }` and `${LOG##*/}` — an
# earlier version of this check stripped those lines and silently stopped counting them.
_nc="$(sed 's/^[[:space:]]*#.*//' "$HB")"
_lint_appends="$(printf '%s' "$_nc" | grep -o 'MSG="\${MSG}' | wc -l | tr -d ' ')"
_lint_assigns="$(printf '%s' "$_nc" | grep -o 'MSG=' | wc -l | tr -d ' ')"
_lint_msg_lines="$(printf '%s\n' "$_nc" | grep -c 'MSG' || true)"
_lint_order_lines="$(printf '%s\n' "$_nc" | grep -cE '(FA[1-4]|FLEETADV)' || true)"
# Shipped: 7 appends of the form MSG="${MSG} …" (ROLE, MAP, PRIORITY, and the inline capacity /
# queue / objective / questions clauses), 10 MSG= occurrences, 11 executable lines mentioning MSG,
# 10 lines touching the order (6 definitions + the 2 body literals that embed it + the 2 += appends
# that add the owner's file-backed OVERNIGHT WORKLIST to those same two body variables).
# ⛔ RE-PINNED 2026-10-21, DELIBERATELY: `executable lines touching the order` moved 8 -> 10 together
# with `executable lines` 494 -> 499, and the diff is exactly the WORKLIST block — two
# `FLEETADV+="${WORKLIST_ORDER}"` appends plus the three lines that build the string
# (`WORKLIST_FILE=`, `WORKLIST_ORDER=""`, and the `[ -s … ] && …` read). The composed literals the
# two pins above read are UNCHANGED (the worklist is appended INTO them at run time), and with no
# worklist file present every golden body stays byte-identical — so the sixteen-state matrix still
# validates exactly the bytes it validated before.
lint(){ # lint <label> <got> <want>
  if [ "$2" = "$3" ]; then
    pass "lint: $1 = $3 (an added statement would change it)"
  else
    fail "lint: $1 is now $2 (expected $3) — a statement was added or removed; if deliberate, update this number in §0 of tests/heartbeat-fleet-advance/run.sh and say why in the commit message"
  fi
}
lint 'MSG="${MSG} …" appends' "$_lint_appends" 7
lint 'MSG= occurrences (anywhere in a line)' "$_lint_assigns" 10
lint 'executable lines mentioning MSG' "$_lint_msg_lines" 12
lint 'executable lines touching the order' "$_lint_order_lines" 10
# ⛔ COMPOSITION, EXACTLY — AND THE EXPECTATIONS ARE FIXED HERE, NOT READ FROM THE SCRIPT.
# "The variant carries the four sentences" permits ADDITION, and "the body is N bytes" permits an equal
# REPLACEMENT: review measured a countermand of the same length as the alert-only elaboration, and a
# countermand inserted INSIDE the order paid for with 26 bytes deleted elsewhere, both green. So both
# composed literals are pinned to their FULL exact text — header, sentences, separators and the alert-
# only elaboration — and the elaboration is asserted ABSENT from the pulse bodies.
_elab_expected="Lanes must be running on real work, not described in a paragraph about load."
_EXPECT_SHORT='⛔ FLEET ADVANCE — an ORDER, not a report. ${FA1} ${FA2} ${FA3} ${FA4} '
_EXPECT_FULL="⛔ FLEET ADVANCE — an ORDER, not a report. (1) \${FA1} (2) \${FA2} ${_elab_expected} (3) \${FA3} \${FA4} "
for _pair in "FLEETADV:$_EXPECT_FULL" "FLEETADV_SHORT:$_EXPECT_SHORT"; do
  _name="${_pair%%:*}"; _want="${_pair#*:}"
  if [ "$(text_of "$_name")" = "$_want" ]; then
    pass "$_name is EXACTLY its documented composition (no added clause, no reordering, no rephrase)"
  else
    fail "$_name differs from its documented composition — a variant may differ only by elaboration (got: $(text_of "$_name"))"
  fi
done
# ⛔ THE ORDER IS EMBEDDED, NOT APPENDED. Exactly two executable references to the composed bodies
# may exist outside their own definitions: the full-body literal and the short-form literal. A third
# reference is a statement that can gate or strip the order; a missing one means a body lost it.
_ref_full="$(printf '%s\n' "$_nc" | grep -cE '^MSG="\$\{MSG\} .*\$\{FLEETADV\}"$' || true)"
_ref_short="$(printf '%s\n' "$_nc" | grep -cE '^  MSG="\[HEARTBEAT .*\$\{FLEETADV_SHORT\}"$' || true)"
if [ "${_ref_full:-0}" = "1" ] && [ "${_ref_short:-0}" = "1" ]; then
  pass "the order is EMBEDDED in both body literals (full body ${_ref_full}, short-form body ${_ref_short}) — there is no append statement to make conditional"
else
  fail "the order is not embedded in the two body literals (full-body references=${_ref_full:-0}, short-form references=${_ref_short:-0}) — a body builds its message without the order, so the order would not ship in it"
  echo "❌ heartbeat-fleet-advance suite: the clause is not wired"; exit 1
fi
# ⛔ THE EGRESS IS PINNED. The message leaves this script through ONE statement, and a send-site
# rewrite (`${MSG:0:400}`, `${MSG/⛔ FLEET ADVANCE*/}`) needs no new line and changes no count — it
# was measured green twice before this check existed. So: the message send in its exact shipped form
# AND position, the recovery send in its exact shipped form, and no slicing/substitution of MSG
# anywhere in the file.
_egress="$(printf '%s\n' "$_nc" | grep -cE '^  err=\$\(cmux send --workspace "\$ORCH_WS" --surface "\$ORCH_SURFACE" "\$MSG\\n" 2>&1\); rc=\$\?$' || true)"
_slicing="$(printf '%s\n' "$_nc" | grep -cE '\$\{?MSG[:/%#]' || true)"
lint 'missing-lib fallback send statements in their exact shipped form' "$_egress" 1
# ⛔ THE SECOND SEND IS AN EGRESS TOO. There are TWO `cmux send` calls in the missing-lib fallback:
# the message, and the recovery `'\n'` that releases a parked composer when the first one returned non-zero.
_egress2="$(printf '%s\n' "$_nc" | grep -cE "^    e2=\\\$\\(cmux send --workspace \"\\\$ORCH_WS\" --surface \"\\\$ORCH_SURFACE\" '\\\\n' 2>&1\\); r2=\\\$\\?\$" || true)"
lint 'missing-lib fallback recovery send statements in their exact shipped form' "$_egress2" 1
# ⛔ ALSO PIN THE SHARED VERIFIED HELPER (`scripts/lib/cmux-nudge-send.sh`, #1187) DIRECTLY.
_NUDGE_LIB="$ROOT/scripts/lib/cmux-nudge-send.sh"
if [ -f "$_NUDGE_LIB" ]; then
  _nl_nc="$(sed 's/^[[:space:]]*#.*//' "$_NUDGE_LIB")"
  _nl_verify="$(printf '%s\n' "$_nl_nc" | grep -cF -- '--timeout "$_vtimeout" --text="$msg"' || true)"
  _nl_raw="$(printf '%s\n' "$_nl_nc" | grep -cE 'cmux send --workspace "\$ws" --surface "\$surface" "\$msg\\n"' || true)"
  _nl_ln="$(printf '%s\n' "$_nl_nc" | grep -cE "cmux send --workspace \"\\\$ws\" --surface \"\\\$surface\" '\\\\n'" || true)"
  _nl_cmux="$(printf '%s\n' "$_nl_nc" | grep -cE '(^|[^[:alnum:]_])cmux[[:space:]]+send' || true)"
  lint 'cmux-nudge-send.sh single =-joined --text="$msg" verify call' "$_nl_verify" 1
  lint 'cmux-nudge-send.sh raw primary send lines' "$_nl_raw" 1
  lint 'cmux-nudge-send.sh bare-Enter lines (SUBMIT_FAILED + raw recovery)' "$_nl_ln" 2
  lint 'cmux-nudge-send.sh total cmux send lines' "$_nl_cmux" 3
else
  fail "missing shared helper $_NUDGE_LIB"
fi
# ⛔ THERE IS A THIRD WAY TO SEND: A NEW STATEMENT. The two lines above pin the two *known* sends by
# text; they say nothing about a THIRD one added anywhere (review appended a backgrounded
# `( sleep 1; cmux send … "CORRECTION: …" ) &` before the final exit and the suite stayed green — the
# body and the receipt were both untouched). So the TOKEN `send` is confined to six known lines, of
# which exactly two spawn cmux, and one spelling of backgrounding is pinned at 0.
# ⛔ THESE ARE LINTS WITH KNOWN BLIND SPOTS, NOT PROPERTIES. Review defeated an earlier version with
# `"$_cx" send` and with `cmux  send` (two spaces, inside a brace group with `&`) and defeated THIS
# version with `_sb=se; _sb="${_sb}nd"; cmux "$_sb" …` — a send that writes no `send` token at all. The
# property is the RUNTIME count below (every executed invocation is recorded and counted per state);
# the token lint exists to catch the common spellings early and to make the known ones explicit.
_send_word="$(printf '%s\n' "$_nc" | grep -cE '(^|[^[:alnum:]_])send([^[:alnum:]_]|$)' | tr -d ' ')"
lint 'lines containing the token send (comment-stripped)' "$_send_word" 8
_send_cmux="$(printf '%s\n' "$_nc" | grep -E '(^|[^[:alnum:]_])send([^[:alnum:]_]|$)' \
  | grep -cE '(^|[^[:alnum:]_])cmux[[:space:]]+send' | tr -d ' ')"
lint 'of those, lines that actually spawn cmux' "$_send_cmux" 2
_bg="$(printf '%s\n' "$_nc" | grep -cE '\)[[:space:]]*&[[:space:]]*$' | tr -d ' ')"
lint 'lines ENDING in & (one spelling of backgrounding; a `) & # comment` tail is NOT caught — residual (d))' "$_bg" 0
_send_ln="$(printf '%s\n' "$_nc" | grep -nE '^  cmux_nudge_send "\$ORCH_WS" "\$ORCH_SURFACE" "\$MSG" "ORCH_HEARTBEAT_VERIFY_TIMEOUT" "\$_hb_tmax" "\$_hb_tdef"$' | head -1 | cut -d: -f1)"
if [ -n "${_send_ln:-}" ]; then
  # Read the NEIGHBOURS from the raw file: the line above the send is a COMMENT, and the comment-strip
  # used for the counts blanks it. Line numbers are the same in both because the strip only blanks.
  _case_prev="$(sed -n "$((_send_ln - 1))p" "$HB")"
  _case_next="$(sed -n "$((_send_ln + 1))p" "$HB")"
else
  _case_prev=""; _case_next=""
fi
# ⛔ NEIGHBOURS ARE A ±1-LINE SAMPLE; THE *SCOPE* IS THE PROPERTY. Pinning the line above and the line
# below is defeated by moving an `if` one line higher (measured green: a balanced
# `if [ "$N_TOTAL" -le 26 ]; then … fi` wrapped around the whole send+rc block, beating the ±1 pins and
# every golden at once). So the block DEPTH at the last MSG= statement and at the send are each pinned
# to a SHIPPED CONSTANT, and the block-keyword LINES are hashed so a compensated rewrite cannot pay for
# a wrapper. (The heuristic ignores comments, blanks and single-line `if …; fi`.)
_depth_at() {
  # Index by RAW line number (NR) over the raw file: the depth counter skips comments and blanks, so
  # it must NOT double as the line counter, or the number the grep produced never matches.
  awk -v want="$1" '
    { line=$0; sub(/^[ \t]+/, "", line)
      if (line ~ /^#/ || line == "") next
      if (line ~ /^(if|while|until|for|case)([ \t]|$)/ && line ~ /(fi|done|esac)[ \t]*$/) { if (NR==want) { print d; exit } next }
      if (line ~ /^(if|while|until|for|case)([ \t]|$)/) d++
      else if (line ~ /^(fi|done|esac)([ \t]|;|$)/) d--
      if (NR==want) { print d; exit }
    }' "$HB"
}
# ⛔ INDENTATION-AGNOSTIC ON PURPOSE: the LAST composition statement is an indented `MSG="$MSG …"`
# inside a guard (`script:1037`), and an earlier version matched only column-0 `MSG=` — so the pin's
# reference was `script:1002` and the claim "same depth as the last composition" was false of the
# shipped file itself. Both depths are now compared against their own SHIPPED CONSTANT, not against
# each other: a reference taken from the artifact cannot fail on it (a lesson already paid for twice).
_last_msg_ln="$(grep -nE '^[[:space:]]*MSG[+]?=' "$HB" | tail -1 | cut -d: -f1)"
_depth_msg="$(_depth_at "${_last_msg_ln:-1}")"
_depth_send="$(_depth_at "${_send_ln:-1}")"
lint 'block depth at the last MSG= statement' "${_depth_msg:-?}" 25
lint 'block depth at the send' "${_depth_send:-?}" 25
# ⛔ AND A WRAPPER KEYED ON A PREDICATE THAT HOLDS IN *EVERY VISITED STATE* IS INVISIBLE TO SAMPLING.
# Review measured `if [ "$N_TOTAL" -le 4 ] || [ "$N_TOTAL" -ge 12 ]; then` wrapped around the send —
# and then defeated two NET counts by paying for the wrapper with a compensating two-line rewrite. So
# the keyword LINES are hashed (`cksum`, POSIX — `md5sum` is not on macOS): any insertion, deletion,
# reorder or rewrite among them changes the digest. A rewritten line with the keywords removed entirely
# is caught by the executable-line count below instead.
_blk_sig="$(grep -E '^[[:space:]]*(if|while|until|for|case|fi|done|esac)([[:space:]]|;|$)' "$HB" \
  | cksum | cut -d' ' -f1-2 | tr -d ' ')"
# ⛔ RE-PINNED 2026-10-19 (#1867), DELIBERATELY, WITH THE DIFF CHECKED: the digest moved from
# 21188013054935 to 40775937054958 because the `WORKING` counter inside this script's Python heredoc
# went from `if v in ("WORKING",): act+=1` to `if v in ("WORKING", "UNATTRIBUTED-WORKING"): act+=1` —
# a REWRITE of one matched line, not an added block. Verified when re-pinning: the matched line COUNT
# is 148 both before and after, and the diff of the matched lines is exactly that one line.
# THE PIN IS COARSE BY DESIGN, and this is its blind spot worth naming: the pattern matches `if`
# inside heredoc PYTHON as well as shell, so any heredoc edit that rewrites such a line re-pins here.
# That direction is the SAFE one — the digest cannot go stale silently — so the lint is UPDATED
# rather than narrowed (narrowing it to shell-only would stop hashing heredoc control lines, a real
# place to hide a gate). Untouched by this change: the executable-line pin below, which did NOT move.
# ⛔ RE-PINNED AGAIN 2026-10-23, DELIBERATELY (a base-only merge onto main): `origin/main`'s #2207
# (`fbbbb31e`) added 7 executable lines to `scripts/orchestrator-heartbeat.sh` and did NOT re-cut this
# pin, so main itself measured 501 against 494. The base merge brings those 7 under this branch's
# pre-merge 499, so the measured value here is 506 and the WORKLIST block is still exactly this
# branch's +5. The block-keyword cksum moves with the same commit; both numbers below are MEASURED at
# this head, not transcribed. The composed literals the two pins above read are UNCHANGED (the
# worklist is appended INTO them at run time), and with no worklist file present every golden body
# stays byte-identical — so the sixteen-state matrix still validates the same bytes.
# That direction is the SAFE one — the digest cannot go stale silently — so the lint is UPDATED
# rather than narrowed (narrowing it to shell-only would stop hashing heredoc control lines, a real
# place to hide a gate).
# ⛔ RE-PINNED A THIRD TIME 2026-10-30, DELIBERATELY, WITH THE DIFF CHECKED — and this one is an
# ADDED BLOCK, not the rewrite the 2026-10-19 note describes. `5ae03cea` (#2898, 2026-10-27) added
# the SINGLE-INSTANCE GUARD to `scripts/orchestrator-heartbeat.sh` (+232 lines, one hunk, at the top
# of the file) and did NOT re-cut either pin here, so main went red on both. Verified when
# re-pinning, rather than assumed: the diff of the MATCHED lines is `0a1,21` — 21 lines INSERTED at
# the head of the sequence, 0 rewritten, 0 deleted, so no existing keyword line moved or changed;
# the byte count half of the digest reconciles exactly (4949 → 5712, and the 763 added bytes are the
# 21 added lines character for character); and the +83 executable lines are the same additive hunk,
# not a change somewhere else (the commit's only other edit is a renumbered header comment). The
# shipped egress is untouched by it: `send` token = 6, MSG reads outside the appends = 0, block
# depth at the last MSG= = 25 and at the send = 24 — all pinned above and all unmoved.
# ⛔ RE-PINNED A FOURTH TIME 2026-10-31, DELIBERATELY, WITH THE DIFF CHECKED — and this one is
# the 2026-10-19 class (a REWRITE of one matched line), not an added block. The 300K→800K context
# clamp move (owner decision 2026-10-31, `docs/ops/cost-config-policy.md` §7.1) teaches the pane
# probe's footer signature to accept `/800k` (pi renders `formatTokens(800000)`), keeping `/300k`
# for historical transcripts — so `_pane_has_pi`'s `for _m in (...)` line changed, and the pattern
# above hashes `for` lines inside heredoc PYTHON as well as shell. Verified when re-pinning, not
# assumed: the matched-line COUNT is 169 before and after, and the diff of the matched lines is
# exactly that one line (`for _m in ("/800k",…)`). The executable-line pin below did NOT move
# (same one-line rewrite), and the shipped egress is untouched: the `send` token, the MSG reads
# outside the appends, and both block depths are unmoved and pinned above.
# ⛔ RE-PINNED A FIFTH TIME 2026-10-31, DELIBERATELY, WITH THE DIFF CHECKED — the SAME line, twice
# in one day, and the second edit is a CORRECTION of the first: `"/1M"`/`"/2M"` are literals pi
# NEVER DRAWS (`formatTokens`: `count < 1e6 → round(count/1000)+"k"`, else
# `(count/1e6).toFixed(1)+"M"` → 1,000,000 and 1,048,576 both render `1.0M`), so the tuple was
# blind to the two windows it most needed to see: the 1,000,000 rollback this PR's own procedure
# prescribes, and the shipped `kimi-k3` window — and `qwen3.8-max` (262144) renders `/262k`, which
# the tuple did not carry either. Verified when re-pinning, not assumed: matched-line COUNT is 169
# before and after, the diff of the matched lines is exactly this one line, and the byte delta
# 5720 → 5732 reconciles character for character (`1.0` twice = +4, `,"/262k"` = +8). The
# executable-line pin below did NOT move, and the shipped egress is untouched.
# ⛔ RE-PINNED A SIXTH TIME 2026-11-10, DELIBERATELY, WITH THE DIFF CHECKED — and this one is an
# ADDITIVE block in the ASK section (agent-infra#2642), not a rewrite. `ask-owner.py` now puts the
# questions it could not score in their own bucket (`unscored=N` on both summary arms) and prints the
# `UNSCORED — the owner queue did not receive this` sentence; the heartbeat therefore SUMS that field
# into N_ASK (so the `ask|` lines that NAME the questions are no longer dropped when the gate scored
# nothing) and logs one ALERT when it is non-zero. Verified when re-pinning, not assumed: the added
# executable lines are exactly FOUR — `N_UNSCORED=…`, the `if`, the `log`, and the `fi` (589 → 593) —
# and the block-keyword signature moved only because that `if`/`fi` pair is itself the added block.
# NOTHING on the shipped egress moved: no `send` token was added, no `$MSG` read was added (the alert
# goes to the LOG, never to the payload), and both block depths are unmoved. The delivered beat was
# already carrying the field — `ASK_EV` is the scan's own last line — so no golden changed either,
# which the byte-for-byte golden assertions below prove rather than assume.
lint 'block-keyword line signature (cksum of the opener/closer lines)' "$_blk_sig" "4744455376055"
# ⛔ AND THE FOOTER SIGNATURE MUST ACCEPT THE BUDGET pi ACTUALLY DRAWS (2026-10-31).
# `_pane_has_pi` decides whether a pane is driven by pi from a footer marker, so a marker that
# does not match the LIVE rendering reads a settled lane as unread/idle — the failure that cost a
# lane 95 minutes (see the function's own note). The owner decision of 2026-10-31 moved the clamp
# 300K → 800K and pi renders `formatTokens(800000)` = `/800k`; `/300k` must stay for historical
# transcripts. `formatTokens` is NOT integer division: 1,000,000 and 1,048,576 render `/1.0M`, so
# `/1.0M` is the marker for the 1,000,000 window this PR's rollback procedure PRESCRIBES and for
# the shipped `kimi-k3` window — the tuple carried the dead `/1M` form instead, i.e. the probe was
# blind to both; `/262k` is the shipped `qwen3.8-max` window. Assert every literal is present in the
# tuple, so deleting any one — or the pair-projecting rewrite that would pin it to one era — fails
# here instead of at a dead lane.
for _needle in '"/800k"' '"/300k"' '"/1.0M"' '"/262k"'; do
  if grep -qF -- "$_needle" <<<"$(grep -F 'for _m in (' "$HB")"; then
    pass "_pane_has_pi's footer signature accepts ${_needle}"
  else
    fail "_pane_has_pi's footer signature no longer accepts ${_needle} — a pane drawing that budget reads as NO PI (a settled lane reported idle)"
  fi
done
# ⛔ AND A NEW STATEMENT IS NOT FREE. The pins above count tokens and structures; a gate written as one
# extra line with no block keyword and no `send` token — `[ "$N_TOTAL" -le 4 ] || exit 0` — was measured
# green, silencing the beat on every 5-11 lane fleet. So the number of executable lines is pinned.
_exec_lines="$(printf '%s\n' "$_nc" | grep -c '[^[:space:]]' | tr -d ' ')"
lint 'executable lines (comment-stripped, non-blank)' "$_exec_lines" 608
case "$_case_prev" in
  'if [ -r "$_nudge_lib" ] && . "$_nudge_lib" 2>/dev/null && command -v cmux_nudge_send >/dev/null 2>&1; then') pass "the primary send sources \$_nudge_lib and verifies cmux_nudge_send immediately above it" ;;
  *)    fail "the line above the primary send is unexpected ('${_case_prev:0:60}') — a conditional was wrapped around the send" ;;
esac
case "$_case_next" in
  '  _no_verdict="$CMUX_NUDGE_NO_VERDICT"'*) pass "the primary send outputs are captured unconditionally on the next line" ;;
  *)    fail "the line after the primary send is unexpected ('${_case_next:0:60}') — its result is now inside a conditional" ;;
esac
lint 'slicing/substitution of MSG anywhere (${MSG…}, $MSG…) ' "$_slicing" 0
_msg_other="$(printf '%s\n' "$_nc" \
  | grep -E '\$(\{)?MSG' \
  | grep -vE 'MSG(\+)?="\$(\{MSG\}|MSG) ' \
  | grep -vE '^  cmux_nudge_send "\$ORCH_WS" "\$ORCH_SURFACE" "\$MSG" "ORCH_HEARTBEAT_VERIFY_TIMEOUT" "\$_hb_tmax" "\$_hb_tdef"$' \
  | grep -vE '^  err=\$\(cmux send --workspace "\$ORCH_WS" --surface "\$ORCH_SURFACE" "\$MSG\\n" 2>&1\); rc=\$\?$' \
  | wc -l | tr -d ' ')"
if [ "${_msg_other:-0}" = "0" ]; then
  pass "no line reads MSG except the body appends and the pinned send (${_msg_other} other)"
else
  fail "${_msg_other} line(s) read \$MSG outside the body appends and the pinned send — the message must leave as the literals themselves; a rewrite on the way out (even a read for a log line) needs a deliberate change here first"
fi

echo ""
# ── the driver ───────────────────────────────────────────────────────────────────────
# A SANDBOXED FULL TICK, not an extraction of the MSG lines: the message is whatever the
# script actually SENDS. Everything the tick reaches for is a stub under $HOME (its own
# resolution root — SCRIPTS/STATE/SD all come from $HOME), plus a `cmux` on $PATH that
# records the send. Nothing here touches real fleet state, and no network is used.
sandbox(){ # sandbox <dir> <ask:0|1> [lanes:empty|busy|wait|cap|alert] [mq:none|bottleneck] [obj:ok|risk] [unscored:0|N]
  local h="$1" ask="$2" lanes="${3:-empty}" mq="${4:-none}" obj="${5:-ok}"
  # ⛔ `ws` IS COMPUTED BEFORE THE `case` THAT USES IT. The capacity row is built with the
  # orchestrator's own workspace id (the fake `cmux sessions list` reports it as live), and an
  # earlier version assigned it after the row was built — so the suite worked only because
  # §1 happened to run first, and a reordered section died with `unbound variable`.
  local ws; ws="$(sed -n 's/^ORCH_WS="\(.*\)"$/\1/p' "$HB")"
  # `read-screen` decides DEAD vs OCCUPIED: a bare-shell prompt makes _shell_visible true, an idle-pi
  # line makes it false. Only the `dead` state gets the prompt.
  local _screen="  idle at the prompt"
  [ "$lanes" = "dead" ] && _screen='user@box ~ % ' 
  mkdir -p "$h/.pi/agent/scripts/lib" "$h/.pi/agent/state" "$h/.pi/agent/sessions/s1" "$h/bin"
  if [ "${STAGE_NO_NUDGE_LIB:-0}" != "1" ]; then
    cp "$ROOT/scripts/lib/cmux-nudge-send.sh" "$h/.pi/agent/scripts/lib/cmux-nudge-send.sh"
  fi
  if [ "${STAGE_NO_CHECKER:-0}" != "1" ]; then
    cp "$ROOT/scripts/lib/cmux_payload.py" "$h/.pi/agent/scripts/lib/cmux_payload.py"
  fi
  # The registry only has to be READABLE (the tick exits early without it) — its content is
  # never the subject of this suite.
  printf 'lane\tws\tsid\n' > "$h/.pi/agent/state/lane-registry.tsv"
  # Every helper the tick calls, answered offline. The default stub strings are part of the
  # GOLDEN: the delivered beats are pinned by length, so changing one changes §1's numbers.
  # ⛔ `unscored` IS A SIXTH INPUT, AND IT HAS TO BE (#2642 review). No state could produce the field
  # this change's headline claim rests on, so the claim was protected by NOTHING: `_blk_sig` cksums
  # only lines that BEGIN with a block keyword (`N_ASK=$(printf … awk …)` does not), `_exec_lines`
  # counts non-blank lines (editing the awk alternation leaves the count at 593), and every golden fed
  # `bounce=` only. Measured by review: the mutant that reverts the entire semantic change
  #   sed -i 's/ || a\[1\]=="unscored"//' scripts/orchestrator-heartbeat.sh
  # left EVERY row green. The summary line is BYTE-IDENTICAL to the default when it is 0, because the
  # delivered beat carries `ASK_EV` and every existing golden pins it.
  if [ "${6:-0}" = "0" ]; then
    printf '#!/usr/bin/env python3\nprint("ASK pass=0 bounce=%s answered=0 scan_failed=0")\n' \
      "$ask" > "$h/.pi/agent/scripts/ask-owner.py"
  else
    # The real scan emits ONE `UNSCORED <repo>#<n>` line per question ABOVE the summary, then the
    # summary. BOTH halves are load-bearing here: the count drives the alert, and the naming line is
    # the thing the `ask|` block is supposed to carry into the log — the half review found missing.
    printf '#!/usr/bin/env python3\nprint("UNSCORED agent-infra#2642 — the owner queue did not receive this (the cause is on the line above)")\nprint("ASK pass=0 bounce=%s answered=0 scan_failed=0 unscored=%s")\n' \
      "$ask" "${6:-0}" > "$h/.pi/agent/scripts/ask-owner.py"
  fi
  printf '#!/usr/bin/env python3\nprint("count=0")\n' > "$h/.pi/agent/scripts/undelivered-answers.py"
  printf '#!/usr/bin/env python3\nprint("DELIVERY 12 open PRs, 8 merged today, 8 P0/P1 PRs blocked")\n' \
    > "$h/.pi/agent/scripts/beta-progress.py"
  case "$mq" in
    bottleneck) printf '#!/usr/bin/env python3\nprint("QUEUE: 31 open VERDICT=BOTTLENECK")\n' ;;
    *)          printf '#!/usr/bin/env python3\nprint("QUEUE: 12 open, no verdict")\n' ;;
  esac > "$h/.pi/agent/scripts/merge-queue.py"
  case "$obj" in
    risk) printf '#!/usr/bin/env python3\nprint("OBJECTIVE VERDICT=FIX-MAIN main=red@abc123")\n' ;;
    *)    printf '#!/usr/bin/env python3\nprint("OBJECTIVE ok")\n' ;;
  esac > "$h/.pi/agent/scripts/objective.py"
  # The fleet view: `lane-status.py` is the ONLY source of N_TOTAL / N_ACT / N_WAIT / N_ALERT.
  case "$lanes" in
    busy)  _rows='[{"lane":"cell-2","ws":"s1","verdict":"WORKING"}]' ;;
    wait)  _rows='[{"lane":"cell-2","ws":"s1","verdict":"WORKING"},{"lane":"5","ws":"w5","verdict":"WAITING-CHILD","child":{"age":1200}}]' ;;
    # an idle lane with a LIVE pi record and no child: the CAPACITY clause fires
    cap)   _rows='[{"lane":"2a","ws":"'"$ws"'","verdict":"DONE-IDLE","stale_s":3600}]' ;;
    # a production-size fleet (this file records fleets up to 26 lanes): the length pin is the ONLY thing
    # that can see fleet size, so a fleet-size-keyed edit is invisible without a big-fleet state
    prod)  _rows='[{"lane":"l1","ws":"w1","verdict":"WORKING"},{"lane":"l2","ws":"w2","verdict":"WAITING-CHILD","child":{"age":1200}},{"lane":"l3","ws":"w3","verdict":"WORKING"},{"lane":"l4","ws":"w4","verdict":"WAITING-CHILD","child":{"age":900}},{"lane":"l5","ws":"w5","verdict":"WORKING"},{"lane":"l6","ws":"w6","verdict":"WAITING-CHILD","child":{"age":600}},{"lane":"l7","ws":"w7","verdict":"WORKING"},{"lane":"l8","ws":"w8","verdict":"WAITING-CHILD","child":{"age":400}},{"lane":"l9","ws":"w9","verdict":"WORKING"},{"lane":"l10","ws":"w10","verdict":"WAITING-CHILD","child":{"age":300}},{"lane":"l11","ws":"w11","verdict":"WORKING"},{"lane":"l12","ws":"w12","verdict":"WAITING-CHILD","child":{"age":200}}]' ;;
    # an ALERT plus free capacity: the full body WITH the capacity clause. Review measured that no
    # state had N_CAP>0 on the full-body path, so wrapping the full body in a capacity test dropped
    # the order with this suite green.
    alertcap) _rows='[{"lane":"2b","ws":"w2","verdict":"EMPTY"},{"lane":"2a","ws":"'"$ws"'","verdict":"DONE-IDLE","stale_s":3600}]' ;;
    # the TOP of the fleet range this file records (up to 26 lanes). A matrix whose largest
    # fleet is 12 lanes cannot see a threshold of 13: review measured `if [ "$N_TOTAL" -lt 13 ]; then`
    # wrapped around the SEND, green, silencing every beat on a 13+ lane fleet.
    huge)  _rows='[{"lane":"l1","ws":"w1","verdict":"WORKING"},{"lane":"l2","ws":"w2","verdict":"WAITING-CHILD","child":{"age":1200}},{"lane":"l3","ws":"w3","verdict":"WORKING"},{"lane":"l4","ws":"w4","verdict":"WAITING-CHILD","child":{"age":900}},{"lane":"l5","ws":"w5","verdict":"WORKING"},{"lane":"l6","ws":"w6","verdict":"WAITING-CHILD","child":{"age":600}},{"lane":"l7","ws":"w7","verdict":"WORKING"},{"lane":"l8","ws":"w8","verdict":"WAITING-CHILD","child":{"age":400}},{"lane":"l9","ws":"w9","verdict":"WORKING"},{"lane":"l10","ws":"w10","verdict":"WAITING-CHILD","child":{"age":300}},{"lane":"l11","ws":"w11","verdict":"WORKING"},{"lane":"l12","ws":"w12","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l13","ws":"w13","verdict":"WORKING"},{"lane":"l14","ws":"w14","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l15","ws":"w15","verdict":"WORKING"},{"lane":"l16","ws":"w16","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l17","ws":"w17","verdict":"WORKING"},{"lane":"l18","ws":"w18","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l19","ws":"w19","verdict":"WORKING"},{"lane":"l20","ws":"w20","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l21","ws":"w21","verdict":"WORKING"},{"lane":"l22","ws":"w22","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l23","ws":"w23","verdict":"WORKING"},{"lane":"l24","ws":"w24","verdict":"WAITING-CHILD","child":{"age":200}},{"lane":"l25","ws":"w25","verdict":"WORKING"},{"lane":"l26","ws":"w26","verdict":"WAITING-CHILD","child":{"age":200}}]' ;;
    # an idle lane whose pane is a BARE SHELL: the DEAD LANES clause fires (the sandbox sets
    # CMUX_SCREEN to a shell prompt). Review measured this clause delivering text no pin had seen.
    # ⛔ A WARM TICK — the one input class this matrix has never had. Every other state is a COLD tick
    # (fresh $HOME, no lane-known.json), so N_KNOWN is 0 everywhere and a guard keyed on it
    # (`[ "${N_KNOWN:-0}" -ge 2 ] && exit 0`) silences the beat on every real fleet tick with this suite
    # green (measured 131/131 by review). Here two verdicts are already "known" (reported within the
    # re-alert window) and a third is fresh, so N_KNOWN=2 and the alert clause fires on the full body.
    # 4 lanes: l2 alerts (fresh EMPTY), l3 and l4 are inside their re-alert window (so they land in the
    # KNOWN bucket, N_KNOWN=2), l1 is an ordinary working lane.
    warm)  _rows='[{"lane":"l1","ws":"w1","verdict":"WORKING"},{"lane":"l2","ws":"w2","verdict":"EMPTY"},{"lane":"l3","ws":"w3","verdict":"EMPTY"},{"lane":"l4","ws":"w4","verdict":"DONE-IDLE","stale_s":3600}]' ;;
    # ⛔ THE ORDINARY FLEET SIZE. The matrix visited 0/1/2/4/12/26 lanes — nothing in 5-11 — so a gate
    # keyed on `[ "$N_TOTAL" -le 4 ] || [ "$N_TOTAL" -ge 12 ]` held in EVERY visited state and silenced
    # the beat on the fleet this tick actually runs (measured green, and the shipped script delivers in
    # a 6-lane fixture while the mutant does not). This state is that band.
    mid)   _rows='[{"lane":"l1","ws":"w1","verdict":"WORKING"},{"lane":"l2","ws":"w2","verdict":"WAITING-CHILD","child":{"age":1200}},{"lane":"l3","ws":"w3","verdict":"WORKING"},{"lane":"l4","ws":"w4","verdict":"WAITING-CHILD","child":{"age":600}},{"lane":"l5","ws":"w5","verdict":"WORKING"},{"lane":"l6","ws":"w6","verdict":"WAITING-CHILD","child":{"age":200}}]' ;;
    dead)  _rows='[{"lane":"2a","ws":"deadws","verdict":"DONE-IDLE","stale_s":3600}]' ;;
    # an idle lane with NO live pi record whose pane is unreadable: the "NO LIVE pi RECORD" clause
    # fires. Review measured this branch delivering text no pin had ever seen.
    nolive) _rows='[{"lane":"2a","ws":"gone","verdict":"DONE-IDLE","stale_s":3600}]' ;;
    # EMPTY/UNBOUND are in NURT but not WEAK, so no screen is attempted and the alert fires
    alert) _rows='[{"lane":"2b","ws":"w2","verdict":"EMPTY"}]' ;;
    *)     _rows='[]' ;;
  esac
  printf '#!/usr/bin/env python3\nimport json,sys\njson.dump(%s, sys.stdout)\n' \
    "$_rows" > "$h/.pi/agent/scripts/lane-status.py"
  # The WARM state's prior verdicts: two already reported inside the hour, so they land in the "known"
  # bucket rather than the alert one. `last_alert` is a far-future epoch so the entry never expires.
  [ "$lanes" = "warm" ] && printf '{"l3|EMPTY":{"last_alert":9999999999,"lane":"l3","verdict":"EMPTY"},"l4|DONE-IDLE":{"last_alert":9999999999,"lane":"l4","verdict":"DONE-IDLE"}}' \
    > "$h/.pi/agent/state/lane-known.json"
  # ⛔ THE SCREEN IS STUBBED TOO. `screened_stalled` shells out to lane-confirm.py by ABSOLUTE path,
  # which escapes this sandbox: on a box where that file exists the suite would call the live Jev
  # screen (real cost, ~30s) and its verdict would move the delivered body. The tick reads the path
  # from $LANE_CONFIRM so this stub is the one it uses; it answers "not stalled" (rc=1).
  printf '#!/usr/bin/env python3\nimport sys\nsys.exit(1)\n' > "$h/.pi/agent/state/lane-confirm.py"
  export LANE_CONFIRM="$h/.pi/agent/state/lane-confirm.py"
  chmod +x "$h/.pi/agent/scripts"/*.py
  # `cmux` — the orchestrator pane must report a live pi (else the liveness guard withholds the
  # send), the pane must not look mid-turn (else the idle guard withholds it), and `send` is
  # recorded verbatim into the session file the tick then greps to verify its own delivery.
  # ⛔ THE MATCH IS ON THE FIRST TWO WORDS AND EVERYTHING ELSE IS LOGGED. Matching only `$1`
  # meant `cmux sessions kill …` was modelled as a read and the beat still went out green.
  # ⛔ TAMPER-EVIDENT RECORDER ACROSS PYTHON `close_fds=True` (#1187 review cycle 1):
  # `cmux_payload.py` spawns `cmux` via Python `subprocess.run(..., close_fds=True)`, which closes
  # inherited fd 9 before reaching the stub. Instead, the stub writes each send event into a FIFO
  # drained continuously by a background `cat` into an UNLINKED sink fifo on fd 9 in the parent.
  # Copying/restoring the FIFO cannot un-send events already drained into fd 9; deleting or replacing
  # it, or killing the drainer, fails the `[ -p "$_sends_pipe" ]` + `HARNESS-END` sentinel check.
  exec 9>&- 2>/dev/null || true
  exec 8>&- 2>/dev/null || true
  if [ -n "${_sends_cat_pid:-}" ]; then
    kill "$_sends_cat_pid" 2>/dev/null || true
    wait "$_sends_cat_pid" 2>/dev/null || true
    _sends_cat_pid=""
  fi
  if [ -n "${_sends_pipe:-}" ]; then rm -f "$_sends_pipe"; _sends_pipe=""; fi
  _sends_sink="$TMP/sink.${h##*/}.fifo"
  rm -f "$_sends_sink"; mkfifo "$_sends_sink"
  exec 9<>"$_sends_sink"
  rm -f "$_sends_sink"
  _sends_pipe="$(mktemp -u "$TMP/pipe.XXXXXX")"
  mkfifo "$_sends_pipe"
  cat "$_sends_pipe" >&9 &
  _sends_cat_pid=$!
  exec 8>"$_sends_pipe"
  cat > "$h/bin/cmux" <<EOF
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "sessions list") echo "workspace=$ws pid_exists=yes label=orchestrator" ;;
  "read-screen --workspace") echo "$_screen" ;;
  "send "*) _last=""; for _a in "\$@"; do _last="\$_a"; done
        printf 'send\n' > "$_sends_pipe"
        printf '%s' "\$_last" | od -An -tx1 | tr -d ' \n' > "\$HOME/.last-send-hex"
        printf '%s' "\$_last" >> "\$HOME/.pi/agent/sessions/s1/hb-11111111-1111-1111-1111-111111111111.jsonl"
        # A FAIL-ABLE SEND. The rc!=0 path is ROUTINE in production (this script's own record: every
        # heartbeat in an 80-minute window logged an rc=1 send error and the text ARRIVED anyway),
        # yet no state could enter it, so anything added inside that branch was unexercised. With the
        # marker present the first send returns 1 but still delivers -- which is the measured
        # production behaviour, and it lets the tick's own delivery poll succeed.
        if [ -f "\$HOME/fail-first-send" ]; then rm -f "\$HOME/fail-first-send"; exit 1; fi
        ;;
  "surface resume") echo "--session' '11111111-1111-1111-1111-111111111111'" ;;
  *) printf '%s\n' "\$*" >> "\$HOME/.pi/agent/stub-unhandled.log" ;;
esac
exit 0
EOF
  chmod +x "$h/bin/cmux"
}
# ⛔ A BASH WATCHDOG, NOT `timeout`: macOS ships neither `timeout` nor `gtimeout` (this repo has
# recorded that more than once, e.g. scripts/orchestrator-harness/selftest.sh), and the owner develops
# on a Mac — with a bare `timeout` every beat would return nothing there and the suite would report
# "a check was removed", which is the opposite of the truth.
run_bounded(){ # run_bounded <secs> <cmd…>
  local secs="$1"; shift
  "$@" & local pid=$!
  # ⛔ POLLED IN THE PARENT, so there is no watchdog subshell and no orphaned `sleep`: killing a
  # wrapper subshell leaves its `sleep` running for the full deadline (measured: 16 `sleep 120`
  # processes alive after a run). Fractional sleep keeps the added latency at ~0.1s per beat.
  local tenths=0 max=$((secs * 10))
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$tenths" -ge "$max" ]; then
      kill -9 "$pid" 2>/dev/null
      break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    tenths=$((tenths + 1))
  done
  wait "$pid" 2>/dev/null
}
# ⛔ `beat` WRITES THE MESSAGE TO A FILE AND PRINTS NOTHING. It used to be called inside `$( )`, which
# put it in a subshell: its `fail` counts were lost and its diagnostic was captured INTO the body it
# was describing (measured: eight "produced NO message" failures printed nowhere, and the operator was
# told a check had been removed instead of "the tick sent nothing").
BEAT_MSG=""
beat(){ # beat <home> <script>; sets BEAT_MSG
  local h="$1" script="$2"
  BEAT_MSG=""
  run_bounded 120 env HOME="$h" PATH="$h/bin:$PATH" bash "$script" >"$h/tick.log" 2>&1
  # A cmux sub-command this fixture does not model means the tick depended on something nobody
  # stubbed: its answer is empty, which can read as a healthy empty fleet. Fail loudly, not green.
  if [ -s "$h/.pi/agent/stub-unhandled.log" ]; then
    fail "the tick called cmux sub-commands the fixture does not model: $(tr '\n' ';' < "$h/.pi/agent/stub-unhandled.log") — stub them before trusting this run"
  fi
  # ⛔ HOW MANY TIMES DID THE TICK ACTUALLY SEND? A static pin sees spellings; this sees EXECUTIONS.
  # Review measured a third egress hidden as `"$_cx" send` and as `cmux  send` inside a brace group —
  # both green against a substring count. The stub records every invocation, so a state's expected
  # count is a property of what ran, not of how it was written.
  local _want_sends="${EXPECT_SENDS:-1}"
  # Drain the channel to a SENTINEL the harness writes ITSELF, so no timeout is needed to know when to
  # stop reading (a fractional `read -t` is not available on the macOS bash 3.2 this suite supports).
  # Anything the SUT wrote before the sentinel is counted; a sentinel written early by the SUT lowers
  # the count, which fails; forged lines raise it, which also fails.
  _got_sends=0
  _saw_end=0
  if [ -n "${_sends_pipe:-}" ] && [ -p "$_sends_pipe" ]; then
    printf 'HARNESS-END\n' > "$_sends_pipe"
  fi
  exec 8>&- 2>/dev/null || true
  if [ -n "${_sends_cat_pid:-}" ]; then
    wait "$_sends_cat_pid" 2>/dev/null || true
    _sends_cat_pid=""
  fi
  if [ -n "${_sends_pipe:-}" ]; then rm -f "$_sends_pipe"; _sends_pipe=""; fi
  while IFS= read -r -t 5 -u 9 _sl; do
    if [ "$_sl" = "HARNESS-END" ]; then _saw_end=1; break; fi
    [ "$_sl" = "send" ] && _got_sends=$((_got_sends + 1))
  done
  if [ "$_saw_end" -ne 1 ]; then
    fail "${h##*/}: send recorder pipe did not deliver HARNESS-END (FIFO replaced, removed, or drainer killed)"
  fi
  if [ "${_got_sends:-0}" = "$_want_sends" ]; then
    pass "${h##*/}: the tick made exactly ${_want_sends} cmux send invocation(s)"
  else
    fail "${h##*/}: the tick made ${_got_sends} cmux send invocation(s), expected ${_want_sends} — another egress executed on this state (a countermand delivered after the beat defeats everything the body pins say)"
  fi
  # ⛔ THE TICK MUST HAVE VERIFIED ITS OWN SEND. When the recorded send does not verify, the tick
  # polls 20x5s; measured, one drifted stub detail turned this suite into 18 minutes of BOTH CI lanes
  # and still passed. `delivered=yes` is the tick's own receipt.
  # The tick's receipt lives in its own log ($STATE/orchestrator-heartbeat.log, i.e. under the sandbox
  # $HOME), not on stdout.
  local _want_deliv="${EXPECT_DELIVERED:-yes}"
  if ! grep -qs "delivered=$_want_deliv" "$h/.pi/agent/state/orchestrator-heartbeat.log" 2>/dev/null; then
    fail "the tick never logged expected 'delivered=$_want_deliv' in its log — a stub drifted or verification regressed"
  fi
  BEAT_MSG="$(cat "$h/.pi/agent/sessions/s1/hb-11111111-1111-1111-1111-111111111111.jsonl" 2>/dev/null)"
  # The tick sends `"$MSG\n"`, and the stub records argv verbatim, so the recording ends with the
  # two literal characters `\` and `n`. Strip them: BEAT_MSG must be the message, not its escape.
  # (A quoted `'\n'` glob inside `case` matches those two characters literally; `${x%\n}` would not,
  # because an unquoted `\` escapes the `n` and the pattern degenerates to "ends with n".)
  case "$BEAT_MSG" in *'\n') BEAT_MSG="${BEAT_MSG%??}" ;; esac
  # The timestamp is the only part of a beat that legitimately changes between runs. Normalise
  # EXACTLY `[HEARTBEAT HH:MM:SS]` — 20 bytes, digits and colons in place — and nothing else.
  # ⛔ NOT "everything up to the first `]`": review injected a countermand INSIDE the bracket and the
  # golden never saw it (measured green), because a loose normalisation eats whatever it finds there.
  case "$BEAT_MSG" in
    '[HEARTBEAT '[0-9][0-9]:[0-9][0-9]:[0-9][0-9]']'*)
      BEAT_MSG="[HEARTBEAT <TS>]${BEAT_MSG:20}" ;;
  esac
  case "$BEAT_MSG" in
    '[HEARTBEAT <TS>]'*) : ;;
    *) fail "the beat does not start with a well-formed [HEARTBEAT HH:MM:SS] header — the golden cannot be normalised, and this is NOT a timestamp problem: the header itself changed" ;;
  esac
}

# The canonical order, restated from #1991. FIXED on purpose — see the header. A change here is a
# change to what the fleet is ordered to do, and must be deliberate.
ORDER=(
  "CHECK THE cmux LANES AND ALL FOUR BOXES (local + the three cloud VMs) and push each toward AUTOPILOT — dispatching, creating PRs, fixing them, merging them UNATTENDED."
  "USE THE CAPACITY, DO NOT REPORT IT: dispatch locally if the local machine has room, on a cloud VM if it is idle."
  "DRIVE THE P0/P1 PRs: name the specific PRs that should land this cycle, take each one to the rail via scripts/admin-merge.sh, and advance agent-infra (cell-2 owns it) toward automating dispatch, PR creation, fixing and merging."
  "A beat that reports state and dispatches nothing is a WASTED BEAT."
)
# ...and the shipped sentences must BE those, not merely resemble them: a reworded instruction is a
# different instruction, and the layer that can silently reword it is the one this suite exists for.
for i in 0 1 2 3; do
  _shipped="$(text_of "FA$((i + 1))")"
  if [ "$_shipped" = "${ORDER[$i]}" ]; then
    pass "FA$((i + 1)) in the shipped script is the canonical sentence, verbatim"
  else
    fail "FA$((i + 1)) does not match the canonical sentence — the order was reworded or edited: got '${_shipped:0:90}...'"
  fi
done

# Exact delivered-body lengths, in BYTES, per state. Each is a GOLDEN of the beat in that state:
# changing any text the beat carries (ROLE, MAP, PRIORITY, a stub string, or the order) changes
# one of these, and the failure names the state and tells you to update it deliberately. The
# `+2` in every number is the tick's own trailing `\n` recorded literally by the cmux stub.
# ⛔ A GOLDEN BODY PER STATE, NOT A LENGTH. A length is a TOTAL: any equal-length substitution inside
# a clause nothing else asserts — review measured the CAPACITY clause rewritten from "hand each the
# next unheld item" to "do not hand any of them work" in the same 99 bytes — passes a length pin, and
# that is the #1991 failure ("a beat that reports state and dispatches nothing") reintroduced in the
# one clause that says how to USE the capacity. Presence and count pins cannot see it either, because
# the substitution is in prose they never look at. So each state's delivered body is compared byte for
# byte against `golden/<state>.txt`.
#
# ⛔ TO CHANGE A GOLDEN, YOU CHANGE IT DELIBERATELY: `UPDATE_GOLDEN=1 bash tests/…` rewrites the files,
# and the diff then shows every changed byte of every beat in the PR. Regenerating is not a fix for a
# red suite — it IS the change, in public. Each golden is also asserted to contain the order and the
# framing, so a golden cannot be regenerated from a script that lost them.
GOLDEN_DIR="$HERE/golden"
golden_check(){ # golden_check <state> <delivered>
  local name="$1"; local body="$2"
  local want; want="$GOLDEN_DIR/$name.txt"
  local got; got="$TMP/got.$name"
  printf '%s' "$body" > "$got"
  if [ "${UPDATE_GOLDEN:-0}" = "1" ]; then
    printf '%s' "$body" > "$want"
    pass "$name: golden REGENERATED (${#body} bytes) — review it in the diff before committing"
    return
  fi
  if [ ! -f "$want" ]; then
    fail "$name: no golden at tests/heartbeat-fleet-advance/golden/$name.txt — run UPDATE_GOLDEN=1 to create it, then review it"
    return
  fi
  # A golden regenerated from a script that lost the order would otherwise lock that loss in.
  if ! hasi "$(cat "$want")" "an order, not a report" \
     || [ "$(count_of "$(cat "$want")" "$(printf '%s' "${ORDER[3]}" | tr '[:upper:]' '[:lower:]')")" != "1" ]; then
    fail "$name: golden/$name.txt does not carry the order exactly once — a golden may not be regenerated from a beat that lost it"
    return
  fi
  # A state that claims to exercise N_KNOWN must actually reach it: the tick logs what it classified,
  # and review measured a guard on N_KNOWN>=2 that everything else here reproduced green.
  if [ "$name" = "warm" ]; then
    if grep -qs 'VERDICTS known=2:' "${STATE_HOME:-/nonexistent}/.pi/agent/state/orchestrator-heartbeat.log"; then
      pass "warm: the tick classified N_KNOWN=2 (the warm path really was reached)"
    else
      fail "warm: the tick did NOT classify N_KNOWN=2 — this state no longer exercises the warm path, so a guard keyed on N_KNOWN is invisible again"
    fi
  fi
  if cmp -s "$want" "$got"; then
    pass "$name: delivered body matches its golden byte for byte (${#body} bytes)"
  else
    # ⛔ Do NOT scrape the offset out of `cmp`'s output: its message embeds BOTH file paths, and the
    # temp path this suite uses carries a pid, so the "offset" could be a number out of the directory
    # name. `cmp -l` prints "byte-octet1 octet2" per difference — take its first field.
    local off
    off="$(cmp -l "$want" "$got" 2>/dev/null | head -1 | awk '{print $1}')"
    fail "$name: delivered body DIFFERS from golden/$name.txt at byte ${off:-?} — expected '$(dd if="$want" bs=1 skip=$((${off:-1}-1)) count=60 2>/dev/null | tr -d '\n')' got '$(dd if="$got" bs=1 skip=$((${off:-1}-1)) count=60 2>/dev/null | tr -d '\n')' (if the change is intended, regenerate with UPDATE_GOLDEN=1 and review the diff)"
  fi
}
order_check(){ # order_check <state> <delivered>
  local name="$1" body="$2" i n ok=1
  for i in 0 1 2 3; do
    n="$(count_of "$body" "$(printf '%s' "${ORDER[$i]}" | tr '[:upper:]' '[:lower:]')")"
    if [ "$n" = "1" ]; then
      pass "  $name: canonical sentence $((i + 1)) VERBATIM, exactly once"
    elif [ "$n" = "0" ]; then
      fail "  $name: MISSING (or reworded) canonical sentence $((i + 1)) — an instruction did not reach this body"
      ok=0
    else
      fail "  $name: canonical sentence $((i + 1)) appears ${n}x — a duplicate append"
      ok=0
    fi
  done
  # THE FRAMING, IN THE DELIVERED TEXT. Pinning it only at the source let a send-site substitution
  # ("an ORDER, not a report." -> "OPTIONAL CONTEXT, REPORTING IS ENOUGH.") ship green, keeping
  # every sentence while inverting what they are.
  if hasi "$body" "an order, not a report"; then
    pass "  $name: carries the framing ('an ORDER, not a report') in the DELIVERED text"
  else
    fail "  $name: lost or reworded the framing ('an ORDER, not a report') — the sentences are there but no longer an order"
    ok=0
  fi
  [ "$ok" = "1" ]
}
# `state` fills BODY and returns 0/1 — no command substitution, so `fail` inside it counts in the
# parent shell and its message reaches the operator.
BODY=""
state(){ # state <name> <ask> <lanes> [mq] [obj]
  local name="$1"; shift
  local h="$TMP/$name"
  if [ "$name" = "rcfail" ]; then
    STAGE_NO_CHECKER=1 STAGE_NO_NUDGE_LIB=0 sandbox "$h" "$@"
    : > "$h/fail-first-send"
    EXPECT_SENDS=2
    EXPECT_DELIVERED=UNVERIFIED
  else
    STAGE_NO_CHECKER=0 STAGE_NO_NUDGE_LIB=0 sandbox "$h" "$@"
    EXPECT_SENDS=2
    EXPECT_DELIVERED=yes
  fi
  beat "$h" "$SUT"
  if [ "$name" != "rcfail" ]; then
    if [ "$(cat "$h/.last-send-hex" 2>/dev/null)" = "0a" ]; then
      pass "$name: verified send #2 is strictly 1-byte newline Enter (0x0a)"
    else
      fail "$name: verified send #2 was not strictly 1-byte newline Enter (hex='$(cat "$h/.last-send-hex" 2>/dev/null)')"
    fi
  fi
  BODY="$BEAT_MSG"
  # The sandbox HOME of the state being checked: `golden_check` reads the tick's OWN log from it
  # (e.g. what it classified), so a state cannot silently stop exercising the path it was added for.
  STATE_HOME="$h"
  if [ -z "$BODY" ]; then
    fail "$name: produced NO message — the tick exited before sending (guard changed, or a stub drifted)"
    return 1
  fi
  return 0
}

echo ""
echo "1. the PLAIN pulse states — no lanes, one working lane, working+waiting-child, and a 12-lane fleet"
# Five states, not one: review measured mutants keyed on N_TOTAL>0, N_TOTAL>1, N_TOTAL>=3 and N_WAIT>0
# that dropped the order in the fleet's commonest states while a single-state driver stayed green, and
# a `if [ "$N_TOTAL" -lt 13 ]` around the SEND that silenced every beat on a 13+ lane fleet (this
# file records fleets up to 26 lanes) with the matrix largest fleet at 12.
# `warm` is NOT in this loop: it takes the FULL body (an alert plus two known verdicts), so it is
# driven below with the other alert states.
for _s in quiet busy wait mid prod huge; do
  case "$_s" in
    quiet) _lanes=empty ;; busy) _lanes=busy ;; wait) _lanes=wait ;; mid) _lanes=mid ;; prod) _lanes=prod ;; huge) _lanes=huge ;;
  esac
  state "$_s" 0 "$_lanes" || continue
  body="$BODY"
  if hasi "$body" "no alerts."; then
    pass "$_s: is the SHORT FORM (the body that rebuilds MSG)"
  else
    fail "$_s: did not take the short form — this state is not testing the pulse path"
  fi
  if hasi "$body" "$(printf '%s' "$_elab_expected" | tr '[:upper:]' '[:lower:]')"; then
    fail "$_s: carries the alert-only elaboration — the SHORT wording is not what shipped"
  else
    pass "$_s: omits the alert-only elaboration (the SHORT wording is what shipped)"
  fi
  # The pulse states carry nothing after the order: it must be what the pane shows LAST. An exact
  # TAIL comparison, not a substring — `*"${ORDER[3]} "*` matches anywhere and a clause appended after
  # the order stayed green (measured, with the length compensated out of the short literal).
  _want="${ORDER[3]}"
  if [ "${body: -${#_want}}" = "$_want" ]; then
    pass "$_s: ENDS with the order's closing sentence (nothing follows it)"
  else
    fail "$_s: does not END with the order's closing sentence — a clause now follows the order, or the order is gone (tail: '${body: -60}')"
  fi
  order_check "$_s" "$body"
  golden_check "$_s" "$body"
done

echo ""
echo "2. the CAPACITY state — a conditional clause present, the order immediately before it"
if state cap 0 cap; then
  body="$BODY"
  if hasi "$body" "capacity:"; then
    pass "cap: the CAPACITY clause really fired (the conditional path is exercised)"
  else
    fail "cap: no CAPACITY clause — this state would not prove the order survives a conditional"
  fi
  # "The order first, the detail it acts on second" is a claim in the script's own comment; it was
  # untested, and swapping the two clauses stayed green. TWO spaces: the order literal ends with a
  # space and the capacity append adds its own separator.
  if hasi "$body" "$(printf '%s' "${ORDER[3]}" | tr '[:upper:]' '[:lower:]') ⛔ capacity:"; then
    pass "cap: the order is immediately followed by the CAPACITY clause (order first, detail second)"
  else
    fail "cap: the CAPACITY clause does not immediately follow the order — the clauses were reordered"
  fi
  order_check cap "$body"
  golden_check cap "$body"
fi

echo ""
echo "2a2. the DEAD-LANES state — a bare-shell pane, the clause that prescribes a RELAUNCH"
state dead 0 dead || true
if [ -n "$BODY" ]; then
  body="$BODY"
  if hasi "$body" "dead lanes"; then
    pass "dead: the DEAD LANES clause really fired"
  else
    fail "dead: the clause did not fire — this state proves nothing new"
  fi
  order_check dead "$body"
  golden_check dead "$body"
fi

echo ""
echo "2b. the NO-LIVE-pi state — a distinct conditional clause no pin had ever seen"
if state nolive 0 nolive; then
  body="$BODY"
  if hasi "$body" "no live pi record"; then
    pass "nolive: the NO LIVE pi RECORD clause really fired"
  else
    fail "nolive: the clause did not fire — this state proves nothing new"
  fi
  order_check nolive "$body"
  golden_check nolive "$body"
fi

echo ""
echo "2c. an ALERT plus free capacity — the FULL body with the capacity clause on it"
if state alertcap 0 alertcap; then
  body="$BODY"
  if hasi "$body" "capacity:" && hasi "$body" "needing attention."; then
    pass "alertcap: the full body carries BOTH the alert and the CAPACITY clause"
  else
    fail "alertcap: did not carry both clauses — the state proves nothing about the full-body capacity path"
  fi
  if hasi "$body" "$(printf '%s' "${ORDER[3]}" | tr '[:upper:]' '[:lower:]') ⛔ capacity:"; then
    pass "alertcap: the order is immediately followed by the CAPACITY clause on the full body too"
  else
    fail "alertcap: the CAPACITY clause does not immediately follow the order on the full body"
  fi
  order_check alertcap "$body"
  golden_check alertcap "$body"
fi

echo ""
echo "3. the ALERT-BODY states — a routed question, an alerting lane, a queue bottleneck, an objective at risk"
if state question 1 empty; then
  body="$BODY"
  if hasi "$body" "needing attention."; then
    pass "question: is the FULL body (built before the short-form overwrite)"
  else
    fail "question: did not take the full-body path — the alert body is unpinned"
  fi
  if hasi "$body" "$(printf '%s' "$_elab_expected" | tr '[:upper:]' '[:lower:]')"; then
    pass "question: carries the alert-only elaboration"
  else
    fail "question: lost its elaboration — the alert body is carrying the short variant"
  fi
  order_check question "$body"
  golden_check question "$body"
fi
# `warm` rides this loop: a fleet with an alert AND two verdicts already reported inside the hour.
# It is the ONLY state that reaches the N_KNOWN>=2 path (every other state is a cold tick), and review
# measured `[ "${N_KNOWN:-0}" -ge 2 ] && exit 0` shipping green against a matrix that had none.
for _pair in "alert:0:alert:none:ok" "bottleneck:0:empty:bottleneck:ok" "objective:0:empty:none:risk" "warm:0:warm:none:ok" "rcfail:0:empty:none:ok"; do
  IFS=: read -r _name _ask _lanes _mq _obj <<< "$_pair"
  state "$_name" "$_ask" "$_lanes" "$_mq" "$_obj" || continue
  body="$BODY"
  order_check "$_name" "$body"
  # ⛔ `rcfail`'s golden ends with the two LITERAL characters `\` `n`, and that is the EGRESS, not a
  # recording artifact: the tick's recovery branch runs `cmux send … '\n'` (single-quoted, so cmux
  # receives backslash-n and types the newline that releases a parked composer), and the double records
  # the argv it was handed verbatim. Every OTHER golden ends with `.` because only this state takes the
  # recovery branch. Do not "tidy" the tail when regenerating it, and do not read it as noise: removing
  # it would silently drop the assertion that the recovery payload is a bare newline.
  golden_check "$_name" "$body"
  if [ "$_name" = "rcfail" ]; then
    # The recovery send's PAYLOAD is the property: it is a bare newline that releases a parked
    # composer. Review appended an order-cancelling sentence to it and the suite stayed green.
    if [ "$(tail -c 2 "$STATE_HOME/.pi/agent/sessions/s1/hb-11111111-1111-1111-1111-111111111111.jsonl")" = '\n' ]; then
      pass "rcfail: the recovery send's payload is exactly the bare newline (nothing else was typed)"
    else
      fail "rcfail: the recovery send carried MORE than a newline — a second egress can carry a countermand"
    fi
    if grep -qs 'WARN send rc=' "$STATE_HOME/.pi/agent/state/orchestrator-heartbeat.log"; then
      pass "rcfail: the tick really took the rc!=0 path (the recovery branch was exercised)"
    else
      fail "rcfail: the tick never saw a failed send — this state no longer exercises the recovery branch"
    fi
    if grep -qs 'verdict=NO-USABLE-CHECKER' "$STATE_HOME/.pi/agent/state/orchestrator-heartbeat.log" \
       && grep -qs 'HEARTBEAT NOT CERTIFIED' "$STATE_HOME/.pi/agent/state/orchestrator-heartbeat.log"; then
      pass "rcfail: missing checker logs verdict=NO-USABLE-CHECKER and HEARTBEAT NOT CERTIFIED"
    else
      fail "rcfail: missing checker did not log NO-USABLE-CHECKER and HEARTBEAT NOT CERTIFIED"
    fi
  fi
done

# missing-lib fallback: cmux-nudge-send.sh absent -> inline raw send (EXPECT_SENDS=1, EXPECT_DELIVERED=UNVERIFIED)
_mlh="$TMP/missinglib"
STAGE_NO_NUDGE_LIB=1 STAGE_NO_CHECKER=1 sandbox "$_mlh" 0 empty
EXPECT_SENDS=1 EXPECT_DELIVERED=UNVERIFIED beat "$_mlh" "$SUT"
if grep -qs 'delivered=UNVERIFIED' "$_mlh/.pi/agent/state/orchestrator-heartbeat.log" \
   && grep -qs 'verdict=NO-USABLE-CHECKER' "$_mlh/.pi/agent/state/orchestrator-heartbeat.log" \
   && grep -qs 'HEARTBEAT NOT CERTIFIED' "$_mlh/.pi/agent/state/orchestrator-heartbeat.log" \
   && grep -qs 'missing ' "$_mlh/.pi/agent/state/orchestrator-heartbeat.log"; then
  pass "missinglib: inline fallback delivers UNVERIFIED with NO-USABLE-CHECKER and missing-lib diag"
else
  fail "missinglib: inline fallback did not log expected UNVERIFIED/NO-USABLE-CHECKER/missing diag"
fi
unset EXPECT_SENDS EXPECT_DELIVERED STAGE_NO_NUDGE_LIB STAGE_NO_CHECKER

echo ""
echo "3b. the UNSCORED state — the field the #2642 claim rests on, which NO other arm could produce"
# ⛔ THIS IS THE ROW THE MUTANT COULD NOT REDDEN (#2642 review). The claim under test is "summing
# `unscored` into N_ASK is what makes the questions reach the log", and nothing asserted it: the two
# structural re-pins in §0 are blind to the awk alternation, and no golden ever carried the field.
# This state feeds `unscored=1`, so BOTH halves fail if the sum is reverted:
#   * the alert needs N_UNSCORED>0 (deleting the block leaves `-` and the row is silent);
#   * the naming line needs N_ASK>0, which is ONLY true because `unscored` is summed — drop
#     `|| a[1]=="unscored"` and N_ASK is 0, the `ask|` block is gated off, and the question that was
#     posted and never queued disappears from the log again.
# The alert must also stay CAUSE-NEUTRAL: `unscored` counts every exit 2, and only one of them is a
# missing key, so a box whose key is present-but-wrong must not be told to provision it.
if state unscored 0 empty none ok 1; then
  body="$BODY"
  _ulog="$STATE_HOME/.pi/agent/state/orchestrator-heartbeat.log"
  if grep -qs 'ALERT ask-gate UNSCORED 1 question(s)' "$_ulog"; then
    pass "unscored: the beat logged the UNSCORED alert (N_UNSCORED reached the log)"
  else
    fail "unscored: no 'ALERT ask-gate UNSCORED 1 question(s)' in the tick log — the field is counted and nothing acts on it"
  fi
  if grep -qs 'ask| UNSCORED agent-infra#2642' "$_ulog"; then
    pass "unscored: the per-question NAMING line reached the log (the ask| block ran)"
  else
    fail "unscored: the naming line did NOT reach the log — 'unscored' is no longer summed into N_ASK, so the ask| block is gated off and only the count is delivered"
  fi
  if grep -qs 'no TypeSafe key on this box' "$_ulog"; then
    fail "unscored: the alert asserts a cause exit 2 does not imply ('no TypeSafe key on this box') — on a box whose key is present and WRONG the operator is sent to provision a key that is already there"
  else
    pass "unscored: the alert does not assert a cause the count cannot know"
  fi
  # The delivered body must not tell the owner the question CLEARED, was SENT BACK or was ANSWERED:
  # an unscored question did none of the three.
  if hasi "$body" "or was unscored"; then
    pass "unscored: the delivered QUESTIONS clause names the fourth bucket (a question in no queue)"
  else
    fail "unscored: the delivered QUESTIONS clause offers only CLEARED/SENT BACK/ANSWERED — it tells the owner an unscored question was handled when it is posted and unqueued"
  fi
  order_check unscored "$body"
fi

echo ""
echo "4. proportionality: the quiet body is the shorter one, and the order clause is bounded"
quiet_body=""; full_body=""
state q1 0 empty && quiet_body="$BODY"
state q2 1 empty && full_body="$BODY"
if [ -n "$quiet_body" ] && [ -n "$full_body" ]; then
  if [ "${#quiet_body}" -lt "${#full_body}" ]; then
    pass "the quiet beat is shorter than the alert beat (${#quiet_body} < ${#full_body} bytes)"
  else
    fail "the quiet beat (${#quiet_body}) is not shorter than the alert beat (${#full_body}) — bodies are swapped"
  fi
fi
_rend="$(text_of FLEETADV_SHORT)"
# Plain parameter expansion — never `eval`. The patterns are single-quoted so bash treats them as
# literal text, and the replacement is the sentence read from the shipped script.
_rend="${_rend//'${FA1}'/$(text_of FA1)}"
_rend="${_rend//'${FA2}'/$(text_of FA2)}"
_rend="${_rend//'${FA3}'/$(text_of FA3)}"
_rend="${_rend//'${FA4}'/$(text_of FA4)}"
# ⛔ A FIXED ceiling on the order's own wording (624 bytes shipped). Deliberately NOT derived from
# the text it bounds: a derived bound relaxes itself when the thing it bounds grows.
# ⛔ THE CEILING IS ON THE SHORT WORDING ONLY (624 bytes shipped). The FULL clause is 713 and is not
# bounded: it rides the alert body, which is already ~4.3k. Saying "the order's wording" here would
# tell a future editor that 713 is under a 700 ceiling.
_order_ceiling=700
if [ "${#_rend}" -lt "$_order_ceiling" ]; then
  pass "the SHORT order wording is under the fixed ${_order_ceiling}-byte ceiling (${#_rend} bytes)"
else
  fail "the SHORT order wording is ${#_rend} bytes, over the fixed ${_order_ceiling}-byte ceiling — it is growing into the full text"
fi

echo ""
echo "5. SENSITIVITY: the same driver against a mutant of the shipped script must FAIL"
# The mutant empties the four SENTENCES and both composed bodies, so the only difference in the
# delivered beat is the order. If the clause still appears, this suite is reading something other
# than the shipped clause and would be permanently green.
MUT="$TMP/mutant.sh"
/usr/bin/python3 - "$HB" "$MUT" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
out = []
for ln in open(src, encoding="utf-8").read().splitlines(True):
    hit = ln.startswith(("FA1=", "FA2=", "FA3=", "FA4=", "FLEETADV=", "FLEETADV_SHORT="))
    out.append(ln.split("=")[0] + '=""\n' if hit else ln)
open(dst, "w", encoding="utf-8").writelines(out)
PY
_mout=""
SUT="$MUT"
state mutant 0 empty && _mout="$BODY"
SUT="$HB"
if [ -z "$_mout" ]; then
  fail "the MUTANT produced no message — the sensitivity check could not run, so nothing is pinned"
elif hasi "$_mout" "fleet advance"; then
  fail "the MUTANT still carried the clause — the assertions above are not reading the shipped text"
else
  pass "emptying the sentences removes the clause from the same driver (assertions are sensitive)"
fi
for _i in 0 1 2 3; do
  if [ "$(count_of "$_mout" "$(printf '%s' "${ORDER[$_i]}" | tr '[:upper:]' '[:lower:]')")" = "0" ]; then
    pass "  the mutant lost canonical sentence $((_i + 1)) — the assertion on it is live, not vacuous"
  else
    fail "  the mutant still carries canonical sentence $((_i + 1)) — that assertion cannot fail"
  fi
done

echo ""
# ── 6) THE OWNER'S OVERNIGHT WORKLIST RIDES THE ORDER — ON BOTH BODIES ──────────────────────────
# MEASURED 2026-10-21: the owner's overnight items lived in `$STATE/OVERNIGHT-WORKLIST.md` and the beat
# carried none of them, so a fleet reading the beat had no line telling it what the owner had asked for
# that night. The block is FILE-BACKED by design (a hardcoded copy keeps ordering work the owner has
# finished) and appends to the TWO body VARIABLES, because the short form REBUILDS `MSG` — an append to
# `MSG` anywhere else is lost on exactly the quiet beat where the worklist matters.
# The assertions read the DELIVERED text of BOTH forms, assert the ticked item ABSENT (shipping a
# `- [x]` line is an order to redo finished work), and a mutant that drops the two appends must lose the
# items — otherwise these checks read something other than the shipped block.
worklist_case(){ # worklist_case <name> <ask> <lanes> ; sets WL_BODY
  local _h="$TMP/$1"; sandbox "$_h" "$2" "$3"
  printf '# Overnight worklist\n- [ ] land the funnel fix\n- [x] an already-ticked item\n- [ ] ship the worklist reminder\n' \
    > "$_h/.pi/agent/state/OVERNIGHT-WORKLIST.md"
  EXPECT_SENDS=2
  EXPECT_DELIVERED=yes
  beat "$_h" "$SUT"
  WL_BODY="$BEAT_MSG"
}
WL_BODY=""
worklist_case wl-quiet 0 empty
if [ -z "$WL_BODY" ]; then
  fail "worklist: the quiet tick produced NO message — the worklist cases could not run"
else
  hasi "$WL_BODY" "no alerts." \
    && pass "worklist: the quiet tick took the SHORT FORM (the body that REBUILDS MSG)" \
    || fail "worklist: the worklist case did not take the short form — the quiet beat is not exercised"
  for _it in "land the funnel fix" "ship the worklist reminder"; do
    if hasi "$WL_BODY" "$_it"; then
      pass "worklist: the QUIET (short-form) beat carries the open item '$_it'"
    else
      fail "worklist: the quiet beat DROPPED the open item '$_it' — the reminder is lost exactly when it matters (tail: '${WL_BODY: -120}')"
    fi
  done
  if hasi "$WL_BODY" "an already-ticked item"; then
    fail "worklist: a TICKED item ('- [x]') was shipped as an order — the beat is telling the fleet to redo finished work"
  else
    pass "worklist: ticked ('- [x]') items are NOT shipped"
  fi
  order_check wl-quiet "$WL_BODY"
fi
# The FULL body (an alerting fleet) must carry them too: one body shipping them is the string having
# been appended to one variable only, which is the defect shape this block exists to avoid.
WL_BODY=""
worklist_case wl-full 1 alert
if [ -z "$WL_BODY" ]; then
  fail "worklist: the alert tick produced NO message — the full-body worklist case could not run"
else
  if hasi "$WL_BODY" "no alerts."; then
    fail "worklist: wl-full took the short form — this case is not exercising the FULL body"
  else
    pass "worklist: wl-full exercised the FULL body (an alerting fleet)"
  fi
  for _it in "land the funnel fix" "ship the worklist reminder"; do
    if hasi "$WL_BODY" "$_it"; then
      pass "worklist: the FULL beat carries the open item '$_it'"
    else
      fail "worklist: the full beat DROPPED the open item '$_it' — only one body variable received the append"
    fi
  done
fi
# SENSITIVITY: drop the two appends and the items must disappear from the SAME driver. Without this a
# check that happened to read the FILE (or the fixture) rather than the beat would stay green over a
# script that ships nothing.
MUTWL="$TMP/mutant-worklist.sh"
grep -Ev '^FLEETADV(_SHORT)?\+=' "$HB" > "$MUTWL" 2>/dev/null || cp "$HB" "$MUTWL"
if [ "$(grep -c 'WORKLIST_ORDER}' "$MUTWL" 2>/dev/null || true)" = "0" ]; then
  SUT="$MUTWL"
  WL_BODY=""
  worklist_case wl-mutant 0 empty
  SUT="$HB"
  if hasi "$WL_BODY" "land the funnel fix"; then
    fail "worklist: the mutant WITHOUT the two appends still shipped the items — these assertions are not reading the shipped block"
  else
    pass "worklist: removing the two appends removes the items from the same driver (assertions are sensitive)"
  fi
else
  fail "worklist: could not build the mutant (the two appends are not each on their own line) — the sensitivity check did not run"
fi

echo ""
echo "7. #4887 anchored NUDGE at= rate-limit read & missing-lib unset MSG guard"
_rl_line="$(grep -m1 '^LAST=' "$HB")"
_rl_log="$TMP/nudge-anchor.log"
printf '01-01 00:00:00 ALERT diag=[NUDGE at=9999999999 delivered=yes]\n' > "$_rl_log"
_rl_got="$(LOG="$_rl_log" bash -c "set -euo pipefail; $_rl_line; printf '%s' \"\${LAST:-}\"")"
if [ -z "$_rl_got" ]; then
  pass "#4887 spoofed diag=[NUDGE at=...] substring is ignored by LAST="
else
  fail "#4887 spoofed diag=[NUDGE at=...] returned '$_rl_got' (expected empty)"
fi
printf '01-01 00:00:00 INFO prefix NUDGE at=8888888888 delivered=yes\n' >> "$_rl_log"
_rl_got="$(LOG="$_rl_log" bash -c "set -euo pipefail; $_rl_line; printf '%s' \"\${LAST:-}\"")"
if [ -z "$_rl_got" ]; then
  pass "#4887 prefixed non-receipt NUDGE at= line is ignored by LAST="
else
  fail "#4887 prefixed non-receipt NUDGE at= returned '$_rl_got' (expected empty)"
fi
printf '01-01 00:01:00 NUDGE at=1700000123 delivered=yes (cadence-floor) gap=5m\n01-01 00:02:00 ALERT diag=[NUDGE at=9999999999 delivered=yes]\n' >> "$_rl_log"
_rl_got="$(LOG="$_rl_log" bash -c "set -euo pipefail; $_rl_line; printf '%s' \"\${LAST:-}\"")"
if [ "$_rl_got" = "1700000123" ]; then
  pass "#4887 anchored receipt wins over trailing spoofed diag=[NUDGE at=...]"
else
  fail "#4887 anchored receipt returned '$_rl_got' (expected 1700000123)"
fi
_rl_mut="$(grep -o 'NUDGE at=[0-9]*' "$_rl_log" 2>/dev/null | tail -1 | cut -d= -f2)"
if [ "$_rl_mut" = "9999999999" ]; then
  pass "#4887 MUT: unanchored grep is spoofed to 9999999999 (discriminates)"
else
  fail "#4887 MUT: unanchored grep returned '$_rl_mut' (expected 9999999999)"
fi
_cn_fallback="$(grep -n 'err=$(cmux send --workspace "\$ORCH_WS" --surface "\$ORCH_SURFACE"' "$ROOT/scripts/cadence-nudge.sh" || true)"
case "$_cn_fallback" in
  *'${MSG:-}\n'*) pass "#4887 cadence-nudge missing-lib fallback guards unset MSG with \${MSG:-}" ;;
  *) fail "#4887 cadence-nudge missing-lib fallback lacks \${MSG:-}: $_cn_fallback" ;;
esac
_cn_fb_line="$(sed -n 's/^[[:space:]]*//p' "$ROOT/scripts/cadence-nudge.sh" | grep -m1 '^err=\$(cmux send --workspace')"
# Assert the INNER rc/err, not the wrapper's exit status: the fallback line ends in
# `rc=$?`, so the wrapper exits 0 even when an unset `$MSG` aborts the command
# substitution under `set -u` (measured: reverting the guard kept the old row green).
_cn_fb_out="$(bash -c "set -u; ORCH_WS=w1; ORCH_SURFACE=s1; unset MSG; cmux() { printf '%s' \"\$*\"; }; $_cn_fb_line; printf 'rc=%s err=%s' \"\$rc\" \"\$err\"" 2>&1 || true)"
case "$_cn_fb_out" in
  "rc=0 err=send --workspace w1 --surface s1"*)
    pass "#4887 cadence-nudge fallback line succeeds under set -u when MSG is unset" ;;
  *)
    fail "#4887 cadence-nudge fallback line failed under set -u with unset MSG (out=$_cn_fb_out)" ;;
esac

echo ""
# ⛔ A FLOOR ON THE ASSERTION COUNT, SET TO THE SHIPPED COUNT EXACTLY. A lower number leaves slack in
# which a single-check guard can be deleted while the suite still reports green (measured in review:
# a 30-of-36 floor absorbed three such deletions). At the exact count any removal is red. Adding
# assertions is safe; REMOVING one means lowering this number deliberately, which is the point.
# ⛔ RE-PINNED 2026-10-21 to 197, DELIBERATELY: §6 (the owner's OVERNIGHT WORKLIST) adds exactly 16
# assertions (the suite printed 181 before it), so leaving the floor at 181 would give away the whole
# block — delete it and `181 -lt 181` is false, i.e. green. That is the slack this comment forbids.
# ⛔ MIN_CHECKS IS THE SHIPPED COUNT, EXACTLY — no slack. The floor assertion itself does not increment
# `checks` (it only ever fails), so the comparison is against the shipped total, and one removed check is
# red. Earlier this sat one below the total and review deleted the `rcfail` recovery-payload guard green.
MIN_CHECKS=243
if [ "$checks" -lt "$MIN_CHECKS" ]; then
  fail "only $checks assertions ran, below the shipped floor of $MIN_CHECKS — a check was removed"
fi
if [ "$failures" -eq 0 ]; then
  echo "✅ heartbeat-fleet-advance suite passed (${checks} assertions)"
  exit 0
fi
echo "❌ heartbeat-fleet-advance suite: $failures of $checks assertion(s) failed"
exit 1
