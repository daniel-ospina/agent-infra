#!/usr/bin/env bash
# spend-governor.test.sh — the spend governor's verdicts, and the mutations that must make them RED
# (agent-infra#4336 Part C).
#
# ⛔ WHAT THIS SUITE EXISTS TO PREVENT: A GOVERNOR THAT ALLOWS EVERYTHING PASSES EVERY NAIVE TEST.
# Every naive arm ("it exits 0", "it prints something", "it runs") is green on a governor with the
# caps deleted. So every arm below asserts a SPECIFIC verdict made by a SPECIFIC cap, and the suite
# carries a MUTATION TABLE (`--mutations`) that applies each cap's mutation to a COPY of the script
# and REQUIRES the matching arm to go red. A mutation that fails to red a test means the test was
# not testing that cap — which is the failure this table is here to catch, not to describe.
#
# THE FIVE REQUIRED VERDICTS (#4336 Part C):
#   1. allowed    — under budget, under the attempt cap, breaker closed
#   2. held       — throttled: the remaining budget is LOW for one more dispatch
#   3. denied     — frozen: the 24 h ceiling is exhausted
#   4. denied     — breaker open (3 consecutive remediation failures), and closed ONLY by a manual reset
#   5. denied     — the ledger is unreadable (THE FALSE-PASS CLASS: it must NEVER be `allowed`)
#
# Plus the two caps' own arms: the per-PR attempt cap, and the 20 % arithmetic.
#
# ⛔ EVERY ARM IS HERMETIC. `PI_CODING_AGENT_DIR` points every arm at its own tmpdir, so no arm can
# read — or write — the operator's real `~/.pi/agent/audit/provider-failover.jsonl`. An arm that
# read the real ledger would be a test of this box's history, green on a quiet box and red on a
# busy one (the defect `cap-disk-report.test.sh` records for its own early stub).
#
# Run:  bash scripts/orchestrator-harness/spend-governor.test.sh
#       bash scripts/orchestrator-harness/spend-governor.test.sh --mutations
set -uo pipefail

bash -n "$0" || { echo "FATAL: the suite itself does not parse (see above)" >&2; exit 2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GOV="$HERE/spend-governor.sh"
[ -f "$GOV" ] || { echo "FATAL: $GOV is missing" >&2; exit 2; }

PASS=0; FAIL=0; FAILED_NAMES=""
ck() { # ck <name> <condition-as-rc> [detail]
  local name="$1" rc="$2" detail="${3:-}"
  if [ "$rc" -eq 0 ]; then PASS=$((PASS+1));
  else FAIL=$((FAIL+1)); FAILED_NAMES="$FAILED_NAMES
  ✗ $name${detail:+ — $detail}"; fi
}

# A fresh hermetic agent dir per arm.
fresh_dir() { PI_CODING_AGENT_DIR="$(mktemp -d)"; export PI_CODING_AGENT_DIR; }
# Point at an explicit gov (for the mutation arms).
G="$GOV"

# Run `decide` and capture "<exit>|<line>".
dec() {
  local out rc
  out="$("$G" decide "$@" 2>/dev/null)"; rc=$?
  printf '%s|%s' "$rc" "$out"
}
# Just the verdict word from the line.
verdict_of() { printf '%s' "${1#*|}" | awk '{print $1}'; }
# A field=value out of the audit line.
field_of() { printf '%s' "${1#*|}" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1; }

# ─────────────────────────────────────────────────────────────────────────────
# 1. ALLOWED — under budget, and the attempt cap not yet spent.
# ─────────────────────────────────────────────────────────────────────────────
arm_allowed() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  "$G" settle --dispatch-id r1 --pr 2 --class remediation --outcome landed --tokens 100000 --quiet
  local r; r="$(dec --pr 9 --class remediation --est-tokens 1000)"
  local v; v="$(verdict_of "$r")"
  [ "${r%%|*}" -eq 0 ] && [ "$v" = "allowed" ] && [ "$(field_of "$r" reason)" = "under-budget" ]
  ck "allowed: under budget exits 0 with reason=under-budget" $? "got $r"
  # The 20 % arithmetic must be VISIBLE on the line: ceiling = 20 % of 1,000,000 = 200,000,
  # remaining = 200,000 − 100,000 = 100,000.
  [ "$(field_of "$r" ceiling)" = "200000" ] && [ "$(field_of "$r" remaining)" = "100000" ]
  ck "allowed: ceiling is 20% of product work (200000) and remaining (100000) is on the line" $? "got $r"
  # ⛔ FAIL-OPEN GUARD: the governor must not silently allow product work THROUGH the ceiling —
  # a product dispatch is allowed for its own reason, and the line must say so.
  local rp; rp="$(dec --pr 10 --class product)"
  [ "$(field_of "$rp" reason)" = "product-work" ]
  ck "allowed: product work is allowed with reason=product-work (not 'under-budget')" $? "got $rp"
}

# ─────────────────────────────────────────────────────────────────────────────
# 2. HELD — throttled, because the remaining budget is low for one more dispatch.
# ─────────────────────────────────────────────────────────────────────────────
arm_held() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  "$G" settle --dispatch-id r1 --pr 2 --class remediation --outcome landed --tokens 100000 --quiet
  # remaining = 100000; est 150000 > remaining => LOW => held, exit 3.
  local r; r="$(dec --pr 11 --class remediation --est-tokens 150000)"
  [ "${r%%|*}" -eq 3 ] && [ "$(verdict_of "$r")" = "held" ] && [ "$(field_of "$r" reason)" = "throttled-low-budget" ]
  ck "held: low budget exits 3 with reason=throttled-low-budget" $? "got $r"
}

# ─────────────────────────────────────────────────────────────────────────────
# 3. FROZEN — the 24 h ceiling is exhausted; DENIED until the window rolls.
# ─────────────────────────────────────────────────────────────────────────────
arm_frozen() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  # Spend remediation to exactly the 200,000 ceiling.
  "$G" settle --dispatch-id r1 --pr 2 --class remediation --outcome failed --tokens 200000 --quiet
  local r; r="$(dec --pr 12 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 4 ] && [ "$(verdict_of "$r")" = "denied" ] && [ "$(field_of "$r" reason)" = "frozen-budget-exhausted" ]
  ck "frozen: exhausted ceiling exits 4 with reason=frozen-budget-exhausted" $? "got $r"
  # remaining must read 0 (never a negative that a reader would have to interpret).
  [ "$(field_of "$r" remaining)" = "0" ]
  ck "frozen: remaining reads 0 on the audit line" $? "got $r"
}

# ─────────────────────────────────────────────────────────────────────────────
# 4. BREAKER — 3 consecutive remediation failures open it; only a manual reset closes it.
# ─────────────────────────────────────────────────────────────────────────────
arm_breaker() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 100000000 --quiet
  local i
  for i in 1 2 3; do
    "$G" settle --dispatch-id "f$i" --pr "2$i" --class remediation --outcome failed --tokens 1000 --quiet
  done
  local r; r="$(dec --pr 40 --class remediation)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "breaker-open" ]
  ck "breaker: 3 consecutive failures exit 4 with reason=breaker-open" $? "got $r"

  # ⛔ NO AUTO-RECOVERY: the breaker must STILL be open on the very next call (a governor that
  # closed itself here would be the endless loop the spec forbids).
  local r2; r2="$(dec --pr 40 --class remediation)"
  [ "${r2%%|*}" -eq 4 ] && [ "$(field_of "$r2" reason)" = "breaker-open" ]
  ck "breaker: stays open on the next call (no auto-recovery)" $? "got $r2"

  # A non-failure in the run breaks the CONSECUTIVE run — this arm keeps the breaker from being a
  # "3 failures ever" latch, which would fire on unrelated dispatches weeks apart.
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 100000000 --quiet
  "$G" settle --dispatch-id a --pr 2 --class remediation --outcome failed --tokens 1 --quiet
  "$G" settle --dispatch-id b --pr 3 --class remediation --outcome failed --tokens 1 --quiet
  "$G" settle --dispatch-id c --pr 4 --class remediation --outcome landed --tokens 1 --quiet
  local r3; r3="$(dec --pr 41 --class remediation --est-tokens 1)"
  [ "${r3%%|*}" -eq 0 ]
  ck "breaker: f,f,landed does NOT open it (consecutive, not cumulative)" $? "got $r3"

  # THE MANUAL RESET is the ONLY close, and it closes it.
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 100000000 --quiet
  for i in 1 2 3; do
    "$G" settle --dispatch-id "g$i" --pr "5$i" --class remediation --outcome failed --tokens 1000 --quiet
  done
  local pre; pre="$(dec --pr 42 --class remediation)"
  [ "${pre%%|*}" -eq 4 ] || { ck "breaker: precondition (open before reset)" 1 "got $pre"; return; }
  "$G" reset-breaker --by test-suite --reason 'loop verified safe' >/dev/null
  local post; post="$(dec --pr 42 --class remediation --est-tokens 1)"
  [ "${post%%|*}" -eq 0 ]
  ck "breaker: manual reset closes it (post-reset exits 0)" $? "got $post"
}

# ─────────────────────────────────────────────────────────────────────────────
# 5. UNMEASURABLE LEDGER — the FALSE-PASS class. It must be DENIED, never allowed.
# ─────────────────────────────────────────────────────────────────────────────
arm_unreadable() {
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  printf 'this is not json at all\n' > "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local r; r="$(dec --pr 50 --class remediation)"
  [ "${r%%|*}" -eq 4 ] && [ "$(verdict_of "$r")" = "denied" ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "unreadable: corrupt ledger exits 4 with reason=ledger-unreadable" $? "got $r"

  # ⛔ NO CLASS ESCAPES IT — a product dispatch is refused too. An unreadable meter cannot justify
  # ANY allowance, because the whole point is that the remaining budget is unknown.
  local rp; rp="$(dec --pr 50 --class product)"
  [ "${rp%%|*}" -eq 4 ] && [ "$(field_of "$rp" reason)" = "ledger-unreadable" ]
  ck "unreadable: product work is ALSO denied (no class escapes an unreadable ledger)" $? "got $rp"

  # A report over it says UNMEASURABLE — it must never print 0-per-PR as if it were good.
  local rep; rep="$("$G" report 2>/dev/null)"
  case "$rep" in *UNMEASURABLE*) ck "unreadable: report says UNMEASURABLE, never a number" 0 ;;
                 *) ck "unreadable: report says UNMEASURABLE, never a number" 1 "got $rep" ;; esac

  # AND "UNREADABLE" IS NOT "EMPTY": a genuinely absent ledger is zero spend, not a refusal.
  # Otherwise the gate is INERT on a fresh box — it could never fire while appearing to protect.
  fresh_dir
  local re; re="$(dec --pr 51 --class remediation)"
  [ "${re%%|*}" -eq 0 ] && [ "$(field_of "$re" reason)" = "no-spend-yet" ]
  ck "unreadable: an ABSENT ledger is zero spend (allowed no-spend-yet), not a refusal" $? "got $re"
}

# ─────────────────────────────────────────────────────────────────────────────
# 6. THE PER-PR ATTEMPT CAP — 3 allowed, then DENIED; and it is PER PR.
# ─────────────────────────────────────────────────────────────────────────────
arm_attempt_cap() {
  fresh_dir
  local i
  for i in 1 2 3; do
    local r; r="$(dec --pr 100 --class remediation)"
    [ "${r%%|*}" -eq 0 ] || { ck "attempt-cap: attempt $i is allowed" 1 "got $r"; return; }
  done
  local r4; r4="$(dec --pr 100 --class remediation)"
  [ "${r4%%|*}" -eq 4 ] && [ "$(field_of "$r4" reason)" = "pr-attempt-cap" ]
  ck "attempt-cap: the 4th attempt for the same PR exits 4 with reason=pr-attempt-cap" $? "got $r4"

  # PER PR — a different PR is unaffected. (A cap that leaked across PRs would freeze the fleet.)
  local other; other="$(dec --pr 101 --class remediation)"
  [ "${other%%|*}" -eq 0 ]
  ck "attempt-cap: a DIFFERENT PR is still allowed (the cap is per PR)" $? "got $other"

  # An override lowers it, and the override is honoured.
  fresh_dir
  local a1; a1="$(dec --pr 200 --class remediation --max-attempts 1)"
  [ "${a1%%|*}" -eq 0 ] || { ck "attempt-cap: first attempt with --max-attempts 1 allowed" 1 "got $a1"; return; }
  local a2; a2="$(dec --pr 200 --class remediation --max-attempts 1)"
  [ "${a2%%|*}" -eq 4 ] && [ "$(field_of "$a2" reason)" = "pr-attempt-cap" ]
  ck "attempt-cap: --max-attempts 1 refuses the 2nd attempt" $? "got $a2"
}

# ─────────────────────────────────────────────────────────────────────────────
# 7. THE 20 % CEILING ARITHMETIC — and that it is a CEILING, not a suggestion.
# ─────────────────────────────────────────────────────────────────────────────
arm_ceiling_arithmetic() {
  fresh_dir
  # 10,000,000 product => ceiling 2,000,000. Spend 1,900,000 remediation => remaining 100,000.
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 10000000 --quiet
  "$G" settle --dispatch-id r1 --pr 2 --class remediation --outcome landed --tokens 1900000 --quiet
  local r; r="$(dec --pr 300 --class remediation --est-tokens 50000)"
  [ "$(field_of "$r" ceiling)" = "2000000" ] && [ "$(field_of "$r" remaining)" = "100000" ] && [ "${r%%|*}" -eq 0 ]
  ck "ceiling: 20% of 10M is 2M, remaining 100000, est 50000 => allowed" $? "got $r"

  # The ceiling-pct knob moves the CEILING, and the verdict follows it (not a decoration).
  local r10; r10="$("$G" decide --pr 301 --class remediation --ceiling-pct 5 --est-tokens 50000 2>/dev/null)"
  # At 5 %: ceiling 500,000, already spent 1,900,000 => remaining negative => frozen.
  case "$r10" in denied*frozen-budget-exhausted*) ck "ceiling: --ceiling-pct 5 with 1.9M spent => frozen" 0 ;;
                    *) ck "ceiling: --ceiling-pct 5 with 1.9M spent => frozen" 1 "got $r10" ;; esac

  # ⛔ REMEDIATION MAY NEVER BE THE WHOLE OF THE SPEND: no product basis at all => denied, even
  # though the arithmetic (ceiling 0, remaining < 0) would also freeze it. The REASON must be the
  # specific one, because it is a different diagnosis (the loop has no product work to justify it).
  fresh_dir
  "$G" settle --dispatch-id r9 --pr 3 --class remediation --outcome landed --tokens 5000 --quiet
  local rn; rn="$(dec --pr 302 --class remediation)"
  [ "${rn%%|*}" -eq 4 ] && [ "$(field_of "$rn" reason)" = "no-product-basis" ]
  ck "ceiling: remediation with zero product work => denied no-product-basis" $? "got $rn"
}

# ─────────────────────────────────────────────────────────────────────────────
# 8. THE FACTORY `report` — the deciding number, with its honesty line.
# ─────────────────────────────────────────────────────────────────────────────
arm_report() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 10000000 --quiet
  "$G" settle --dispatch-id r1 --pr 100 --class remediation --outcome landed --tokens 400000 --quiet
  "$G" settle --dispatch-id r2 --pr 100 --class remediation --outcome landed --tokens 600000 --quiet
  local rep; rep="$("$G" report 2>/dev/null)"
  case "$rep" in
    *"remediation-tokens-per-landed-pr=1000000"*) ck "report: 1M tokens over 1 landed PR = 1000000" 0 ;;
    *) ck "report: 1M tokens over 1 landed PR = 1000000" 1 "got $rep" ;;
  esac
  case "$rep" in *token_measurable=2/2*) ck "report: prints its coverage denominator" 0 ;;
                   *) ck "report: prints its coverage denominator" 1 "got $rep" ;; esac

  # An unmeasurable row is a LOWER BOUND, and the line must SAY so — a reader who saw only a
  # falling number would tune up instead of throttling down, which is the failure this metric
  # exists to prevent.
  "$G" settle --dispatch-id r3 --pr 101 --class remediation --outcome landed --transcript /nonexistent --quiet
  local rep2; rep2="$("$G" report 2>/dev/null)"
  case "$rep2" in *NOTE=*) ck "report: an unmeasurable dispatch produces the NOTE (a lower bound)" 0 ;;
                   *) ck "report: an unmeasurable dispatch produces the NOTE (a lower bound)" 1 "got $rep2" ;; esac
}

# ─────────────────────────────────────────────────────────────────────────────
# 9. USAGE ERRORS are exit 2, NOT a verdict (a typo must never look like a denial).
# ─────────────────────────────────────────────────────────────────────────────
arm_usage() {
  fresh_dir
  local rc
  "$G" decide --class remediation >/dev/null 2>&1; rc=$?; [ "$rc" -eq 2 ]
  ck "usage: decide without --pr is exit 2, not a verdict" $? "rc=$rc"
  "$G" decide --pr 1 --class nonsense >/dev/null 2>&1; rc=$?; [ "$rc" -eq 2 ]
  ck "usage: an unknown --class is exit 2" $? "rc=$rc"
  "$G" reset-breaker --by x >/dev/null 2>&1; rc=$?; [ "$rc" -eq 2 ]
  ck "usage: reset-breaker without --reason is exit 2 (a reset is attributable)" $? "rc=$rc"
  "$G" bogus-verb >/dev/null 2>&1; rc=$?; [ "$rc" -eq 2 ]
  ck "usage: an unknown verb is exit 2" $? "rc=$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# 10. THE AUDIT LEDGER is APPEND-ONLY and every decision is in it.
# ─────────────────────────────────────────────────────────────────────────────
arm_ledger() {
  fresh_dir
  "$G" decide --pr 500 --class remediation --quiet
  "$G" decide --pr 501 --class product --quiet
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local n; n="$(jq -c 'select(.event=="spend-governor")' "$f" 2>/dev/null | wc -l | tr -d ' ')"
  [ "$n" = "2" ]
  ck "ledger: two decisions append two audit rows" $? "rows=$n"
  # Each row carries the verdict, the reason, and the REMAINING budget (the spec's audit line).
  jq -e 'select(.event=="spend-governor") | has("verdict") and has("reason") and has("remaining")' "$f" >/dev/null 2>&1
  ck "ledger: every audit row carries verdict + reason + remaining" $?
  # And NOTHING is ever rewritten: the file only grows.
  local before after
  before="$(wc -l < "$f" | tr -d ' ')"
  "$G" decide --pr 502 --class product --quiet >/dev/null
  after="$(wc -l < "$f" | tr -d ' ')"
  [ "$after" -eq $((before + 1)) ]
  ck "ledger: append-only (one decision adds exactly one line)" $? "before=$before after=$after"
}

# ─────────────────────────────────────────────────────────────────────────────
# 11. THE TOKEN METER IS THE EXISTING ONE — a real transcript is read, not invented.
# ─────────────────────────────────────────────────────────────────────────────
arm_reads_transcript_meter() {
  fresh_dir
  # A minimal pi-shaped transcript: two assistant messages carrying `message.usage.totalTokens`.
  local t="$PI_CODING_AGENT_DIR/fake-transcript.jsonl"
  cat > "$t" <<'JSONL'
{"type":"message","message":{"role":"assistant","usage":{"input":100,"output":50,"totalTokens":150}}}
{"type":"message","message":{"role":"assistant","usage":{"input":200,"output":100,"totalTokens":300}}}
JSONL
  "$G" settle --dispatch-id t1 --pr 600 --class remediation --outcome landed --transcript "$t" --quiet
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local got; got="$(jq -r 'select(.event=="spend-governor-settle") | .tokens' "$f" 2>/dev/null)"
  [ "$got" = "450" ]
  ck "meter: the token sum is read from message.usage.totalTokens (150+300=450)" $? "got $got"

  # ⛔ A transcript that yields NO usage is recorded as null (UNATTRIBUTABLE), NEVER as 0 — a 0
  # would read as "this dispatch was free" and silently under-count the numerator.
  printf '{"type":"message","message":{"role":"assistant"}}\n' > "$t"
  "$G" settle --dispatch-id t2 --pr 601 --class remediation --outcome landed --transcript "$t" --quiet
  got="$(jq -r 'select(.dispatchId=="t2") | if .tokens == null then "null" else (.tokens|tostring) end' "$f" 2>/dev/null)"
  [ "$got" = "null" ]
  ck "meter: a usage-less transcript records null (unattributable), never 0" $? "got $got"
}

# ─────────────────────────────────────────────────────────────────────────────
# 12. UNMEASURED — a meter that cannot be read HOLDS, it never allows (#4336 7576841116).
# ─────────────────────────────────────────────────────────────────────────────
arm_unmeasured() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  # A transcript that EXISTS but carries nothing parseable: the meter was attempted and failed.
  local t="$PI_CODING_AGENT_DIR/broken.jsonl"
  printf 'not json at all\n' > "$t"
  "$G" settle --dispatch-id u1 --pr 2 --class remediation --outcome landed --transcript "$t" --quiet
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local got; got="$(jq -r 'select(.dispatchId=="u1") | if .tokens == null then "null" else (.tokens|tostring) end' "$f" 2>/dev/null)"
  [ "$got" = "null" ]
  ck "unmeasured: an unparseable transcript records null (unmeasured), never 0" $? "got $got"

  # ⛔ THE RECORDED DECISION, VERBATIM: "a transcript that exists but cannot be parsed is `held`,
  # never `allowed`". The budget here is ample (remaining 200000, est 1) — so a lazily-written
  # governor would ALLOW. The held verdict can only come from the unmeasured arm.
  local r; r="$(dec --pr 700 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 3 ] && [ "$(verdict_of "$r")" = "held" ] && [ "$(field_of "$r" reason)" = "unmeasured-spend" ]
  ck "unmeasured: an unmeasured dispatch HOLDS the gate (exit 3, reason=unmeasured-spend)" $? "got $r"
  [ "$(field_of "$r" unmeasured)" = "1" ]
  ck "unmeasured: the count is on the audit line (unmeasured=1)" $? "got $r"

  # AND THE OTHER SIDE OF THE DECISION: "a row with no transcript and a no-model-call reason is a
  # genuine 0". A genuine zero must NOT hold — conflating it with unmeasured would hold the gate
  # forever on spend that provably never happened (an inert gate).
  fresh_dir
  "$G" settle --dispatch-id p9 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  "$G" settle --dispatch-id n1 --pr 2 --class remediation --outcome failed --no-model-call --quiet
  got="$(jq -r 'select(.dispatchId=="n1") | .tokens' "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl" 2>/dev/null)"
  [ "$got" = "0" ]
  ck "unmeasured: --no-model-call records a GENUINE 0, not null" $? "got $got"
  local rn; rn="$(dec --pr 701 --class remediation --est-tokens 1)"
  [ "${rn%%|*}" -eq 0 ] && [ "$(field_of "$rn" unmeasured)" = "0" ]
  ck "unmeasured: a genuine no-model-call zero does NOT hold the gate" $? "got $rn"

  # A no-model-call row cannot also claim a meter — the two are contradictory inputs.
  local rc; "$G" settle --dispatch-id z --pr 3 --class remediation --outcome failed \
      --no-model-call --tokens 5 >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "unmeasured: --no-model-call with --tokens is exit 2 (contradictory inputs)" $? "rc=$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# 13. UNATTRIBUTED — no usable class ⇒ EXCLUDED from numerator AND denominator, COUNTED.
# ─────────────────────────────────────────────────────────────────────────────
arm_unattributed() {
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local now; now="$(date -u +%s)"
  # A settle row written by a caller that declared no class (the pre-field shape).
  jq -cn --argjson e "$now" \
    '{ts:"x",epoch:$e,event:"spend-governor-settle",dispatchId:"x1",class:"",outcome:"landed",tokens:500000}' \
    >> "$f"
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  local r; r="$(dec --pr 800 --class remediation --est-tokens 1)"
  # EXCLUDED from the numerator: remaining is the FULL 200000 ceiling, not 200000 − 500000.
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" remaining)" = "200000" ]
  ck "unattributed: a class-less row is EXCLUDED from the numerator" $? "got $r"
  # COUNTED, so the exclusion is visible rather than silent.
  [ "$(field_of "$r" unattributed)" = "1" ]
  ck "unattributed: the exclusion is COUNTED on the audit line (unattributed=1)" $? "got $r"
  # And never folded into product: the ceiling stays 20 % of 1,000,000 = 200,000.
  [ "$(field_of "$r" ceiling)" = "200000" ] && [ "$(field_of "$r" product)" = "1000000" ]
  ck "unattributed: a class-less row never widens the ceiling (never folded into product)" $? "got $r"
}

# ─────────────────────────────────────────────────────────────────────────────
# 14. P1-1 — A FAILED AUDIT APPEND IS A REFUSAL, never `allowed`.
# The per-PR cap is the structural bound on the ratchet and it counts ROWS. An unwritable ledger is
# exactly the state a long unattended lane reaches (permissions fault, full disk), so "cannot
# record" must never be answered with "allowed": the count would re-read 0 forever.
# ─────────────────────────────────────────────────────────────────────────────
arm_append_failure() {
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR"
  # A REGULAR FILE where the audit DIRECTORY must be — the reviewer's reproduction shape, and it is
  # root-proof (a permission bit would not fail for a root-run CI job). `append_row`'s `mkdir -p`
  # fails, so the row is never written.
  : > "$PI_CODING_AGENT_DIR/audit"

  local i allowed=0 first="" r
  for i in 1 2 3 4 5 6; do
    r="$(dec --pr 970 --class remediation --est-tokens 1)"
    [ -n "$first" ] || first="$r"
    [ "${r%%|*}" -eq 0 ] && allowed=$((allowed+1))
  done
  # ⛔ THE BUG, IN ONE NUMBER: six dispatches for ONE PR and not one of them was allowed.
  [ "$allowed" -eq 0 ]
  ck "append-failure: six dispatches for one PR yield ZERO allowed (cap cannot count => must not grant)" $? \
     "allowed=$allowed first=$first"
  # ...and the refusal is the SPECIFIC fail-closed reason, not an accidental freeze elsewhere.
  [ "${first%%|*}" -eq 4 ] && [ "$(field_of "$first" reason)" = "append-failed" ]
  ck "append-failure: exit 4 with reason=append-failed" $? "got $first"
  # ⛔ NOT EVEN PRODUCT WORK ESCAPES IT — an unrecordable decision is unrecordable for every class.
  local rp; rp="$(dec --pr 971 --class product)"
  [ "${rp%%|*}" -eq 4 ] && [ "$(field_of "$rp" reason)" = "append-failed" ]
  ck "append-failure: product work is ALSO refused when the ledger cannot be written" $? "got $rp"

  # AND ONCE THE LEDGER IS WRITABLE the count DOES advance — proving the refusal is about recording,
  # not a governor that has simply stopped answering.
  fresh_dir
  local a; a="$(dec --pr 972 --class remediation --max-attempts 1)"
  [ "${a%%|*}" -eq 0 ] || { ck "append-failure: precondition (writable ledger allows)" 1 "got $a"; return; }
  local b; b="$(dec --pr 972 --class remediation --max-attempts 1)"
  [ "${b%%|*}" -eq 4 ] && [ "$(field_of "$b" reason)" = "pr-attempt-cap" ] && [ "$(field_of "$b" attempts)" = "1/1" ]
  ck "append-failure: a WRITABLE ledger still advances the count (1/1 => pr-attempt-cap)" $? "got $b"
}

# ─────────────────────────────────────────────────────────────────────────────
# 15. P1-2 — NO AMBIENT-ENV BYPASS. `SPEND_GOVERNOR_LEDGER` used to RESET THE METER TO ZERO.
# It did not disable the gate — it turned a freeze into an allow. Every environment a lane could
# carry must keep the freeze.
# ─────────────────────────────────────────────────────────────────────────────
arm_env_bypass() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  "$G" settle --dispatch-id r1 --pr 2 --class remediation --outcome failed --tokens 200000 --quiet
  local base; base="$(dec --pr 980 --class remediation --est-tokens 1)"
  [ "${base%%|*}" -eq 4 ] && [ "$(field_of "$base" reason)" = "frozen-budget-exhausted" ] \
    || { ck "env-bypass: precondition (frozen without the override)" 1 "got $base"; return; }
  # THE BYPASS, verbatim from the review: an empty ledger path made a freeze read as `allowed`.
  local empty; empty="$(mktemp)"
  local r; r="$(SPEND_GOVERNOR_LEDGER="$empty" "$G" decide --pr 980 --class remediation --est-tokens 1 2>/dev/null)"
  case "$r" in
    allowed*) ck "env-bypass: SPEND_GOVERNOR_LEDGER cannot turn a freeze into an allow" 1 "got $r" ;;
    *)        ck "env-bypass: SPEND_GOVERNOR_LEDGER cannot turn a freeze into an allow" 0 ;;
  esac
  rm -f "$empty"
  # ...and the variable is GONE, not merely unhounoured-but-present (a future edit could re-wire it).
  # Assert the EXPANSION is absent, not the bare name — the file documents the removal in prose.
  ! grep -Fq '${SPEND_GOVERNOR_LEDGER' "$GOV"
  ck "env-bypass: the override is removed from the script, not just unused" $?
}

# ─────────────────────────────────────────────────────────────────────────────
# 16. P1-3 — A MISSING LEDGER INSIDE AN EXISTING audit/ IS UNREADABLE, not "zero spend".
# The writer creates the dir and the file together, so a surviving dir is the signature of a delete.
# ─────────────────────────────────────────────────────────────────────────────
arm_missing_ledger() {
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"          # dir exists, file does not
  local r; r="$(dec --pr 990 --class remediation)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "missing-ledger: absent file inside an existing audit/ dir => denied ledger-unreadable" $? "got $r"
  [ "$(field_of "$r" coverage)" = "ledger-UNREADABLE" ]
  ck "missing-ledger: coverage reads ledger-UNREADABLE (never ledger-EMPTY)" $? "got $r"
  # ⛔ AND IT DOES NOT SELF-HEAL: the FIRST denied call must not CREATE the missing ledger, or the
  # very next call reads a "fine" (empty) ledger with the recorded spend gone — a one-call denial is
  # not a freeze. NOT EVEN PRODUCT WORK escapes it: a deleted meter cannot justify ANY allowance.
  local rp; rp="$(dec --pr 990 --class product)"
  [ "${rp%%|*}" -eq 4 ] && [ "$(field_of "$rp" reason)" = "ledger-unreadable" ]
  ck "missing-ledger: product work is ALSO denied (no class escapes)" $? "got $rp"
  [ ! -e "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl" ]
  ck "missing-ledger: the denial does NOT recreate the ledger (the freeze outlives the call)" $?
  # THE OTHER SIDE, so the gate is not inert: a genuinely fresh box (no dir at all) is EMPTY and allowed.
  fresh_dir
  local re; re="$(dec --pr 991 --class remediation)"
  [ "${re%%|*}" -eq 0 ] && [ "$(field_of "$re" reason)" = "no-spend-yet" ]
  ck "missing-ledger: a FRESH box (no agent audit dir) is still allowed no-spend-yet" $? "got $re"
}

# ─────────────────────────────────────────────────────────────────────────────
# 17. P1-4 — THE EXEC BIT IS LOAD-BEARING: this suite EXECs "$G", so 100644 reds every arm.
# The tree object is authoritative — a `chmod` on a working copy cannot change it (#4003).
# ─────────────────────────────────────────────────────────────────────────────
arm_exec_bit() {
  [ -x "$GOV" ]
  ck "exec-bit: the governor is executable on disk" $? "$GOV not -x"
  local root
  if root="$(git -C "$HERE" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$root" ]; then
    local mode
    mode="$( cd "$root" && git ls-files -s -- scripts/orchestrator-harness/spend-governor.sh | awk '{print $1}' )"
    [ "$mode" = "100755" ]
    ck "exec-bit: the TRACKED mode is 100755 (not 100644)" $? "mode='$mode'"
  fi
  # And the suite really does exec it: a child process must run the file directly.
  "$GOV" --help >/dev/null 2>&1
  ck "exec-bit: the file can be executed directly (not only via 'bash <f>')" $?
  local help_out
  help_out="$("$GOV" --help 2>/dev/null)"
  case "$help_out" in
    *spend-governor.test.sh*) ck "exec-bit: --help includes the TESTS line (header range not truncated)" 0 ;;
    *) ck "exec-bit: --help includes the TESTS line (header range not truncated)" 1 "got ${help_out##*$'\n'}" ;;
  esac
}

# ─────────────────────────────────────────────────────────────────────────────
# 18. P2-1 — THE ATTEMPT CAP COUNTS REMEDIATION ALLOWANCES, not every allowance.
# ─────────────────────────────────────────────────────────────────────────────
arm_attempt_cap_class() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 100000000 --quiet
  local i
  for i in 1 2 3; do
    local rp; rp="$(dec --pr 995 --class product)"
    [ "${rp%%|*}" -eq 0 ] || { ck "attempt-cap-class: product attempt $i allowed" 1 "got $rp"; return; }
  done
  # THREE product allowances must NOT consume the remediation budget.
  local rr; rr="$(dec --pr 995 --class remediation --est-tokens 1)"
  [ "${rr%%|*}" -eq 0 ] && [ "$(field_of "$rr" attempts)" = "0/3" ]
  ck "attempt-cap-class: product allowances do NOT consume the remediation attempt budget" $? "got $rr"
  # ...but remediation allowances still do (the cap is not simply weakened).
  local a; a="$(dec --pr 996 --class remediation --max-attempts 1)"
  local b; b="$(dec --pr 996 --class remediation --max-attempts 1)"
  [ "${a%%|*}" -eq 0 ] && [ "${b%%|*}" -eq 4 ] && [ "$(field_of "$b" reason)" = "pr-attempt-cap" ]
  ck "attempt-cap-class: remediation allowances still consume it (2nd at --max-attempts 1 denied)" $? "a=$a b=$b"
}

# ─────────────────────────────────────────────────────────────────────────────
# 19. INVALID LEDGER ROWS — non-object / non-finite rows must FAIL CLOSED, never allow.
# Top-level `null` and `NaN` used to pass through `jq -c .` (which normalizes `NaN` to `null` and
# serializes `Infinity`) and the aggregates read an empty stream as zero spend => exit 0 allowed.
# ─────────────────────────────────────────────────────────────────────────────
arm_invalid_ledger_rows() {
  local bad r
  for bad in 'null' 'NaN' 'Infinity' '[1,2]' '"text"' '42' 'true'; do
    fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
    printf '%s\n' "$bad" > "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
    r="$(dec --pr 1100 --class remediation --est-tokens 1)"
    [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
    ck "invalid-row: top-level $bad ledger row => denied ledger-unreadable (never allowed)" $? "got $r"
  done
  # A nested non-finite number is rejected too (before serialization can silently lose it).
  local nf
  for nf in 'NaN' 'Infinity' '-Infinity'; do
    fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
    printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"nf","class":"remediation","outcome":"landed","tokens":%s}\n' \
      "$(date -u +%s)" "$nf" > "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
    r="$(dec --pr 1101 --class remediation --est-tokens 1)"
    [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
    ck "invalid-row: non-finite token value $nf => denied ledger-unreadable" $? "got $r"
  done
  # Non-finite values OUTSIDE settle `tokens` stay rejected by the finite-number guard (so removing
  # that guard alone still reddens this arm).
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  printf '{"ts":"x","epoch":%s,"event":"dispatch-outcome","extra":NaN}\n' "$(date -u +%s)" \
    > "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  r="$(dec --pr 1101 --class product)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "invalid-row: non-finite number in a non-settle field => denied ledger-unreadable" $? "got $r"
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  printf '{"ts":"x","epoch":%s,"event":"dispatch-outcome","extra":Infinity}\n' "$(date -u +%s)" \
    > "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  r="$(dec --pr 1101 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "invalid-row: Infinity in a non-settle field => denied ledger-unreadable" $? "got $r"
  # No class escapes an invalid ledger row.
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  printf 'null\n' > "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  r="$(dec --pr 1102 --class product)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "invalid-row: product work is ALSO denied on an invalid row (no class escapes)" $? "got $r"
  # A genuinely valid object ledger path is not broken by the stricter validation.
  fresh_dir
  r="$(dec --pr 1103 --class product)"
  [ "${r%%|*}" -eq 0 ]
  ck "invalid-row: a valid object ledger still allows product work" $? "got $r"
}

# ─────────────────────────────────────────────────────────────────────────────
# 20. FAILED SETTLE — an unresolved-spend barrier must survive the failure.
# An infinite transcript token sum exits 2 before recording anything; without a durable marker the
# next decide reads zero spend and allows (exit 0), instead of holding (exit 3).
# ─────────────────────────────────────────────────────────────────────────────
_check_invalid_transcript() {
  local label="$1" did="$2" pr="$3" payload="$4"
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  local tf="$PI_CODING_AGENT_DIR/invalid-$did.jsonl"
  printf '%s\n' "$payload" > "$tf"
  local irc
  "$G" settle --dispatch-id "$did" --pr "$pr" --class remediation --outcome failed --transcript "$tf" >/dev/null 2>&1; irc=$?
  [ "$irc" -eq 2 ]
  ck "failed-settle ($label): settle exits 2" $? "rc=$irc"
  local lf="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  jq -e --arg did "$did" \
    'select(.event=="spend-governor-settle" and .dispatchId==$did) | (.tokens == null) and (.unresolved == true) and (.reason == "settle-failed")' \
    "$lf" >/dev/null 2>&1
  ck "failed-settle ($label): appends unresolved-spend row (tokens=null, unresolved=true, reason=settle-failed)" $?
  local drp; drp="$(dec --pr "$((pr + 1))" --class product)"
  [ "${drp%%|*}" -eq 3 ] && [ "$(verdict_of "$drp")" = "held" ] && [ "$(field_of "$drp" reason)" = "unmeasured-spend" ]
  ck "failed-settle ($label): subsequent product decide holds (exit 3, reason=unmeasured-spend)" $? "got $drp"
  local drr; drr="$(dec --pr "$((pr + 2))" --class remediation --est-tokens 1)"
  [ "${drr%%|*}" -eq 3 ] && [ "$(verdict_of "$drr")" = "held" ] && [ "$(field_of "$drr" reason)" = "unmeasured-spend" ]
  ck "failed-settle ($label): subsequent remediation decide holds (exit 3, reason=unmeasured-spend)" $? "got $drr"
}

arm_failed_settle_barrier() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  local t="$PI_CODING_AGENT_DIR/infinite-transcript.jsonl"
  printf '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":1e999}}}\n' > "$t"
  local rc
  "$G" settle --dispatch-id inf1 --pr 220 --class remediation --outcome failed --transcript "$t" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "failed-settle: an infinite transcript token sum still exits 2" $? "rc=$rc"
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  jq -e 'select(.event=="spend-governor-settle" and .dispatchId=="inf1") | (.tokens == null) and (.unresolved == true)' "$f" >/dev/null 2>&1
  ck "failed-settle: records an append-only unresolved-spend barrier row (tokens=null, unresolved=true)" $?
  local r; r="$(dec --pr 221 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 3 ] && [ "$(verdict_of "$r")" = "held" ] && [ "$(field_of "$r" reason)" = "unmeasured-spend" ]
  ck "failed-settle: the next remediation decide HOLDS exit 3 (never allowed)" $? "got $r"
  local rp; rp="$(dec --pr 222 --class product)"
  [ "${rp%%|*}" -eq 3 ] && [ "$(verdict_of "$rp")" = "held" ] && [ "$(field_of "$rp" reason)" = "unmeasured-spend" ]
  ck "failed-settle: the barrier holds product work too (no class escapes unresolved spend)" $? "got $rp"

  # Even with NO product basis the next remediation decide holds (not allowed).
  fresh_dir
  local t2="$PI_CODING_AGENT_DIR/infinite-transcript-2.jsonl"
  printf '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":1e999}}}\n' > "$t2"
  "$G" settle --dispatch-id inf2 --pr 223 --class remediation --outcome failed --transcript "$t2" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ] || { ck "failed-settle: no-product-basis precondition exit 2" 1 "rc=$rc"; return; }
  local r2; r2="$(dec --pr 224 --class remediation --est-tokens 1)"
  [ "${r2%%|*}" -eq 3 ] && [ "$(verdict_of "$r2")" = "held" ] && [ "$(field_of "$r2" reason)" = "unmeasured-spend" ]
  ck "failed-settle: barrier holds even with zero product basis (exit 3, not allowed)" $? "got $r2"

  local nl=$'\n'
  _check_invalid_transcript "single NaN" inv1 230 \
    '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":NaN}}}'
  _check_invalid_transcript "mixed [100, NaN]" inv2 233 \
    '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":100}}}'"$nl"'{"type":"message","message":{"role":"assistant","usage":{"totalTokens":NaN}}}'
  _check_invalid_transcript "overflowing [1e308, 1e308]" inv3 236 \
    '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":1e308}}}'"$nl"'{"type":"message","message":{"role":"assistant","usage":{"totalTokens":1e308}}}'
  _check_invalid_transcript "cancelling [100, -100]" inv4 239 \
    '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":100}}}'"$nl"'{"type":"message","message":{"role":"assistant","usage":{"totalTokens":-100}}}'
  _check_invalid_transcript "float [0.5, 0.5]" inv5 242 \
    '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":0.5}}}'"$nl"'{"type":"message","message":{"role":"assistant","usage":{"totalTokens":0.5}}}'
  _check_invalid_transcript "mixed [100, oops]" inv6 245 \
    '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":100}}}'"$nl"'{"type":"message","message":{"role":"assistant","usage":{"totalTokens":"oops"}}}'
}

# ─────────────────────────────────────────────────────────────────────────────
# 21. BREAKER LATCH — an open remediation breaker only closes by manual reset.
# Unrelated product settlements used to fall into the reset branch and close it; product rows also
# reset the consecutive failure count.
# ─────────────────────────────────────────────────────────────────────────────
arm_breaker_latch() {
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 100000000 --quiet
  local i
  for i in 1 2 3; do
    "$G" settle --dispatch-id "lf$i" --pr "3$i" --class remediation --outcome failed --tokens 1000 --quiet
  done
  local r; r="$(dec --pr 410 --class remediation)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "breaker-open" ] \
    || { ck "breaker-latch: precondition (open after 3 remediation failures)" 1 "got $r"; return; }
  # An unrelated PRODUCT settlement must not close an open breaker.
  "$G" settle --dispatch-id pu1 --pr 2 --class product --outcome landed --tokens 123456 --quiet
  local r2; r2="$(dec --pr 410 --class remediation --est-tokens 1)"
  [ "${r2%%|*}" -eq 4 ] && [ "$(field_of "$r2" reason)" = "breaker-open" ]
  ck "breaker-latch: open breaker stays latched across an unrelated product settlement" $? "got $r2"
  # A product failure must not close it either.
  "$G" settle --dispatch-id pu2 --pr 3 --class product --outcome failed --tokens 1000 --quiet
  local r3; r3="$(dec --pr 410 --class remediation --est-tokens 1)"
  [ "${r3%%|*}" -eq 4 ] && [ "$(field_of "$r3" reason)" = "breaker-open" ]
  ck "breaker-latch: open breaker stays latched across a product failure too" $? "got $r3"
  # A remediation landing while open does NOT auto-close it (manual reset only).
  "$G" settle --dispatch-id rl --pr 4 --class remediation --outcome landed --tokens 1000 --quiet
  local r4; r4="$(dec --pr 410 --class remediation --est-tokens 1)"
  [ "${r4%%|*}" -eq 4 ] && [ "$(field_of "$r4" reason)" = "breaker-open" ]
  ck "breaker-latch: open breaker stays latched across a remediation landing (manual reset only)" $? "got $r4"
  # Manual reset is still the only close.
  "$G" reset-breaker --by test-suite --reason 'breaker latch verified' >/dev/null
  local post; post="$(dec --pr 410 --class remediation --est-tokens 1)"
  [ "${post%%|*}" -eq 0 ] && [ "$(field_of "$post" breaker)" = "closed" ]
  ck "breaker-latch: manual reset still closes the latched breaker" $? "got $post"
  # Product settlements also do not reset the consecutive COUNT while closed.
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 100000000 --quiet
  "$G" settle --dispatch-id x1 --pr 2 --class remediation --outcome failed --tokens 1 --quiet
  "$G" settle --dispatch-id pu --pr 3 --class product --outcome landed --tokens 1 --quiet
  "$G" settle --dispatch-id x2 --pr 4 --class remediation --outcome failed --tokens 1 --quiet
  "$G" settle --dispatch-id x3 --pr 5 --class remediation --outcome failed --tokens 1 --quiet
  local ro; ro="$(dec --pr 411 --class remediation --est-tokens 1)"
  [ "${ro%%|*}" -eq 4 ] && [ "$(field_of "$ro" reason)" = "breaker-open" ]
  ck "breaker-latch: unrelated product settlement does not reset the consecutive failure count" $? "got $ro"
}

# ─────────────────────────────────────────────────────────────────────────────
# 22. SETTLE TOKEN BOUNDS — a spend-governor-settle row with non-uint / overflow tokens is an
# unreadable ledger (exit 4 denied ledger-unreadable), never a Bash arithmetic crash or a
# negative-spend subtraction; the ceiling multiply saturates instead of wrapping.
# ─────────────────────────────────────────────────────────────────────────────
arm_settle_token_bounds() {
  local bad cls r now f i rc tf
  # Floats, scientific-notation giants, negatives, int64 overflow and >2^53-1 values are rejected
  # for BOTH classes (no class escapes), never rc=1 or allowed.
  for bad in '1.5' '1e308' '-500' '9223372036854775807' '9007199254740992' '10000000000000000' '100000000000000000000'; do
    for cls in product remediation; do
      fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
      now="$(date -u +%s)"
      f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
      if [ "$cls" = "product" ]; then
        printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"bad","class":"product","outcome":"landed","tokens":%s}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"ok","class":"remediation","outcome":"landed","tokens":1000}\n' \
          "$now" "$bad" "$now" > "$f"
        r="$(dec --pr 1200 --class remediation --est-tokens 1)"
      else
        printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"bad","class":"remediation","outcome":"landed","tokens":%s}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"ok","class":"product","outcome":"landed","tokens":1000000}\n' \
          "$now" "$bad" "$now" > "$f"
        r="$(dec --pr 1200 --class product)"
      fi
      [ "${r%%|*}" -eq 4 ] && [ "$(verdict_of "$r")" = "denied" ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
      ck "settle-bounds: $cls tokens=$bad => denied ledger-unreadable" $? "got $r"
    done
  done

  # The per-row max bound is validated at LEDGER READ for every row, even one outside the rolling
  # window: an old-epoch >2^53-1 row must still be ledger-unreadable (the window sum guard never
  # sees it), so removing the per-row bound reddens this case.
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n{"ts":"x","epoch":1,"event":"spend-governor-settle","dispatchId":"old","class":"remediation","outcome":"landed","tokens":9007199254740992}\n' \
    "$now" > "$f"
  r="$(dec --pr 1216 --class product)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "settle-bounds: old-epoch oversized settle row is still ledger-unreadable (read-time row bound)" $? "got $r"

  # Per-row non-negative is load-bearing even when sums cancel: +500000 and -500000 sum to a
  # valid integer, so a sum-only guard would allow the negative row to subtract spend.
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"a","class":"remediation","outcome":"landed","tokens":500000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"b","class":"remediation","outcome":"landed","tokens":-500000}\n' \
    "$now" "$now" "$now" > "$f"
  r="$(dec --pr 1201 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "settle-bounds: cancelling negative remediation row (+500000/-500000) => denied ledger-unreadable" $? "got $r"

  # Per-row integrality is load-bearing even when fractions sum to an integer: 0.5 + 0.5 = 1.
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"a","class":"remediation","outcome":"landed","tokens":0.5}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"b","class":"remediation","outcome":"landed","tokens":0.5}\n' \
    "$now" "$now" "$now" > "$f"
  r="$(dec --pr 1202 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "settle-bounds: fractional rows summing to an integer (0.5+0.5) => denied ledger-unreadable" $? "got $r"

  # A window token sum above 2^53-1 (where jq also loses exact integers / switches to exponent
  # notation) is refused as ledger-unreadable; product and remediation sums are both guarded.
  # Two individually valid max-ish rows whose sum is exactly 1e16 (jq prints "1e+16" exponent form).
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"a","class":"product","outcome":"landed","tokens":5000000000000000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"b","class":"product","outcome":"landed","tokens":5000000000000000}\n' \
    "$now" "$now" > "$f"
  r="$(dec --pr 1202 --class product)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "settle-bounds: product window sum of exactly 1e16 => denied ledger-unreadable" $? "got $r"

  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  : > "$f"; i=0
  while [ "$i" -lt 112 ]; do
    printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"s%s","class":"product","outcome":"landed","tokens":9007199254740991}\n' "$now" "$i" >> "$f"
    i=$((i + 1))
  done
  r="$(dec --pr 1203 --class product)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "settle-bounds: product window sum above 2^53-1 => denied ledger-unreadable" $? "got $r"

  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n' "$now" > "$f"
  i=0
  while [ "$i" -lt 112 ]; do
    printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"r%s","class":"remediation","outcome":"landed","tokens":9007199254740991}\n' "$now" "$i" >> "$f"
    i=$((i + 1))
  done
  r="$(dec --pr 1204 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "ledger-unreadable" ]
  ck "settle-bounds: remediation window sum above 2^53-1 => denied ledger-unreadable" $? "got $r"

  # A settle row with tokens:null stays unmeasured (held), NOT unreadable.
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"u","class":"remediation","outcome":"landed","tokens":null}\n' \
    "$now" "$now" > "$f"
  r="$(dec --pr 1205 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 3 ] && [ "$(field_of "$r" reason)" = "unmeasured-spend" ]
  ck "settle-bounds: tokens:null remains unmeasured (held), not ledger-unreadable" $? "got $r"

  # Non-settle ledger rows keep their numeric compatibility (float / 1e308 / negative tokens fields
  # on unrelated events are ignored by the settle-row validator).
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  jq -cn --argjson e "$now" '{ts:"x",epoch:$e,event:"dispatch-outcome",tokens:1.5}' >> "$f"
  jq -cn --argjson e "$now" '{ts:"x",epoch:$e,event:"dispatch-outcome",tokens:1e308}' >> "$f"
  jq -cn --argjson e "$now" '{ts:"x",epoch:$e,event:"dispatch-outcome",tokens:-500}' >> "$f"
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  r="$(dec --pr 1206 --class product)"
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" reason)" = "product-work" ]
  ck "settle-bounds: non-settle rows with arbitrary numeric tokens do not make the ledger unreadable" $? "got $r"

  # Ceiling multiplication overflow saturates at MAX_SAFE_UINT (a distinct value from the product
  # input) instead of wrapping negative; exact arithmetic would be 5e17.
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 5000000000000000 --quiet
  r="$(dec --pr 1207 --class remediation --est-tokens 1 --ceiling-pct 10000)"
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" ceiling)" = "9007199254740991" ] && [ "$(field_of "$r" remaining)" = "9007199254740991" ]
  ck "settle-bounds: overflowing ceiling multiplication saturates (never wraps negative)" $? "got $r"

  # Non-overflowing boundary arithmetic stays exact just under the sentinel (ceiling != sentinel).
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 9007199254740990 --quiet
  r="$(dec --pr 1208 --class remediation --est-tokens 1 --ceiling-pct 100)"
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" ceiling)" = "9007199254740990" ]
  ck "settle-bounds: exact boundary ceiling (max-1 tokens at 100%) is computed without saturation" $? "got $r"

  # The documented INCLUSIVE limit 2^53-1 itself is accepted by both writer and reader.
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 9007199254740991 --quiet
  r="$(dec --pr 1214 --class remediation --est-tokens 1 --ceiling-pct 100)"
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" ceiling)" = "9007199254740991" ] && [ "$(field_of "$r" remaining)" = "9007199254740991" ]
  ck "settle-bounds: inclusive 2^53-1 limit is accepted by writer and reader" $? "got $r"

  # A hand-written tokens:-0 settle row is numerically zero and must normalize to 0, not poison the
  # ledger via the new sum guard (window_tokens uses the conditional floor normalization so jq
  # prints "0", not "-0").
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"z","class":"remediation","outcome":"landed","tokens":-0}\n' \
    "$now" "$now" > "$f"
  r="$(dec --pr 1213 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" remaining)" = "200000" ]
  ck "settle-bounds: tokens:-0 normalizes to zero (not ledger-unreadable)" $? "got $r"

  # Integer-valued number literals (1.0, 1e2) are accepted by the reader and normalized to plain
  # integers by floor, so the window sum guard agrees with the reader instead of poisoning it.
  fresh_dir; mkdir -p "$PI_CODING_AGENT_DIR/audit"
  now="$(date -u +%s)"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  printf '{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"p","class":"product","outcome":"landed","tokens":1000000}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"a","class":"remediation","outcome":"landed","tokens":1.0}\n{"ts":"x","epoch":%s,"event":"spend-governor-settle","dispatchId":"b","class":"remediation","outcome":"landed","tokens":1e2}\n' \
    "$now" "$now" "$now" > "$f"
  r="$(dec --pr 1215 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 0 ] && [ "$(field_of "$r" remediation)" = "101" ]
  ck "settle-bounds: integer-valued literals (1.0, 1e2) normalize to 101 (not ledger-unreadable)" $? "got $r"

  # The WRITER must not create a row the READER refuses: an oversized --tokens or transcript sum
  # routes through the unresolved-spend barrier (exit 2, tokens:null, unresolved:true) and the next
  # decide HOLDS (exit 3 unmeasured-spend), never a permanent ledger-unreadable state.
  fresh_dir
  rc=0
  "$G" settle --dispatch-id over1 --pr 1300 --class product --outcome landed --tokens 9007199254740992 >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "settle-bounds: settle --tokens above 2^53-1 exits 2" $? "rc=$rc"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  jq -e 'select(.dispatchId=="over1") | (.tokens == null) and (.unresolved == true) and (.reason == "settle-failed")' "$f" >/dev/null 2>&1
  ck "settle-bounds: oversized --tokens records the unresolved-spend barrier row" $?
  r="$(dec --pr 1301 --class product)"
  [ "${r%%|*}" -eq 3 ] && [ "$(field_of "$r" reason)" = "unmeasured-spend" ]
  ck "settle-bounds: after oversized --tokens, decide holds unmeasured-spend (not ledger-unreadable)" $? "got $r"

  fresh_dir
  tf="$PI_CODING_AGENT_DIR/overflow-transcript.jsonl"
  printf '{"type":"message","message":{"role":"assistant","usage":{"totalTokens":10000000000000000}}}\n' > "$tf"
  rc=0
  "$G" settle --dispatch-id over2 --pr 1302 --class product --outcome landed --transcript "$tf" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "settle-bounds: transcript token sum above 2^53-1 exits 2" $? "rc=$rc"
  f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  jq -e 'select(.dispatchId=="over2") | (.tokens == null) and (.unresolved == true) and (.reason == "settle-failed")' "$f" >/dev/null 2>&1
  ck "settle-bounds: oversized transcript sum records the unresolved-spend barrier row" $?
  r="$(dec --pr 1303 --class product)"
  [ "${r%%|*}" -eq 3 ] && [ "$(field_of "$r" reason)" = "unmeasured-spend" ]
  ck "settle-bounds: after oversized transcript sum, decide holds unmeasured-spend" $? "got $r"

  # An out-of-range --ceiling-pct or --est-tokens is a usage error (exit 2), never a wrapped
  # comparison/ceiling/allow. Leading-zero decimals are rejected (Bash $(( )) reads them as octal).
  fresh_dir
  "$G" settle --dispatch-id p1 --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  "$G" decide --pr 1209 --class remediation --ceiling-pct 100000000000000000000 >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "settle-bounds: --ceiling-pct beyond safe uint range is exit 2 (usage error)" $? "rc=$rc"
  "$G" decide --pr 1210 --class remediation --est-tokens 9223372036854775808 >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "settle-bounds: --est-tokens beyond safe uint range is exit 2 (usage error)" $? "rc=$rc"
  "$G" decide --pr 1211 --class remediation --ceiling-pct 08 >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "settle-bounds: leading-zero --ceiling-pct 08 is exit 2 (never octal/crash)" $? "rc=$rc"
  "$G" decide --pr 1212 --class remediation --ceiling-pct 020 >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 2 ]
  ck "settle-bounds: leading-zero --ceiling-pct 020 is exit 2 (never octal 16%)" $? "rc=$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# 23. jq ROW-CONSTRUCTION GUARD (#5140) — a failed `jq -cn` must not append a blank line.
# `append_row "$(jq -cn ...)"` discards jq's exit status: a jq failure yields an empty string,
# `printf '%s\n' "" >> ledger` appends a BLANK LINE, and the verb exits 0. Both unguarded sites
# (`cmd_settle`, `cmd_reset_breaker`) must instead exit 2 with an explicit stderr error and append
# 0 bytes / 0 blank lines.
# ─────────────────────────────────────────────────────────────────────────────
# A jq shim that fails ONLY row construction (`jq -cn`) so the governor's other jq reads keep
# working. Echoes the shim directory; the caller prepends it to PATH and restores PATH itself.
install_jq_cn_failing_shim() {
  local d real
  real="$(command -v jq)"
  d="$(mktemp -d)"
  cat > "$d/jq" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in -cn) printf 'jq: simulated row-construction failure\n' >&2; exit 5 ;; esac
done
exec "$real" "\$@"
SH
  chmod +x "$d/jq"
  printf '%s' "$d"
}

arm_settle_jq_guard() {
  fresh_dir
  "$G" settle --dispatch-id seed --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local before_bytes before_lines
  before_bytes="$(wc -c < "$f" | tr -d ' ')"
  before_lines="$(wc -l < "$f" | tr -d ' ')"
  local shim saved_path rc=0 errf
  shim="$(install_jq_cn_failing_shim)"
  errf="$PI_CODING_AGENT_DIR/settle-jq.err"
  saved_path="$PATH"
  PATH="$shim:$PATH"; export PATH
  "$G" settle --dispatch-id jqfail --pr 50 --class remediation --outcome failed --tokens 1234 --quiet >/dev/null 2>"$errf" || rc=$?
  PATH="$saved_path"; export PATH
  rm -rf "$shim"
  [ "$rc" -eq 2 ]
  ck "settle-jq-guard: a failed jq -cn row build exits 2 (EXIT_USAGE)" $? "rc=$rc"
  grep -q 'spend-governor: settle:' "$errf" && grep -q 'could NOT be built' "$errf"
  ck "settle-jq-guard: explicit stderr error names settle and the failed row construction" $? "stderr=$(cat "$errf")"
  local after_bytes after_lines
  after_bytes="$(wc -c < "$f" | tr -d ' ')"
  after_lines="$(wc -l < "$f" | tr -d ' ')"
  [ "$after_bytes" -eq "$before_bytes" ] && [ "$after_lines" -eq "$before_lines" ]
  ck "settle-jq-guard: appends 0 bytes and 0 lines to the ledger" $? "bytes $before_bytes->$after_bytes lines $before_lines->$after_lines"
  [ "$(grep -c '^[[:space:]]*$' "$f")" -eq 0 ]
  ck "settle-jq-guard: ledger keeps 0 blank lines" $?
}

arm_reset_breaker_jq_guard() {
  fresh_dir
  "$G" settle --dispatch-id seed --pr 1 --class product --outcome landed --tokens 1000000 --quiet
  local i
  for i in 1 2 3; do
    "$G" settle --dispatch-id "rf$i" --pr "6$i" --class remediation --outcome failed --tokens 1000 --quiet
  done
  local f="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
  local before_bytes before_lines
  before_bytes="$(wc -c < "$f" | tr -d ' ')"
  before_lines="$(wc -l < "$f" | tr -d ' ')"
  local shim saved_path rc=0 errf
  shim="$(install_jq_cn_failing_shim)"
  errf="$PI_CODING_AGENT_DIR/reset-jq.err"
  saved_path="$PATH"
  PATH="$shim:$PATH"; export PATH
  "$G" reset-breaker --by operator --reason 'simulated jq failure test' >/dev/null 2>"$errf" || rc=$?
  PATH="$saved_path"; export PATH
  rm -rf "$shim"
  [ "$rc" -eq 2 ]
  ck "reset-jq-guard: a failed jq -cn row build exits 2 (EXIT_USAGE)" $? "rc=$rc"
  grep -q 'spend-governor: reset-breaker:' "$errf" && grep -q 'could NOT be built' "$errf"
  ck "reset-jq-guard: explicit stderr error names reset-breaker and the failed row construction" $? "stderr=$(cat "$errf")"
  local after_bytes after_lines
  after_bytes="$(wc -c < "$f" | tr -d ' ')"
  after_lines="$(wc -l < "$f" | tr -d ' ')"
  [ "$after_bytes" -eq "$before_bytes" ] && [ "$after_lines" -eq "$before_lines" ]
  ck "reset-jq-guard: appends 0 bytes and 0 lines to the ledger" $? "bytes $before_bytes->$after_bytes lines $before_lines->$after_lines"
  [ "$(grep -c '^[[:space:]]*$' "$f")" -eq 0 ]
  ck "reset-jq-guard: ledger keeps 0 blank lines" $?
  local r; r="$(dec --pr 61 --class remediation --est-tokens 1)"
  [ "${r%%|*}" -eq 4 ] && [ "$(field_of "$r" reason)" = "breaker-open" ]
  ck "reset-jq-guard: breaker is STILL OPEN after the failed reset (exit 4, reason=breaker-open)" $? "got $r"
}

# ─────────────────────────────────────────────────────────────────────────────
# THE MUTATION TABLE — each cap mutated, and the matching arm MUST go RED.
#
# ⛔ WHY THIS IS THE REAL TEST: a governor that allows everything passes every arm above if the
# arms only check "it ran". These arms mutate the SCRIPT and require the SPECIFIC verdict to
# disappear. A mutation that leaves the suite green proves the suite was not testing that cap.
#
# Each row is: <name>|<old>|<new>|<the arm that must fail>.
# ⛔ ONE LINE PER ROW — the table is `|`-delimited, so a multi-line `old`/`new` splits into phantom
# rows (measured while writing this suite: one multi-line row produced 7 bogus rows, each reported
# as a mutation failure against text that was never a mutation). A mutation whose source text spans
# lines needs its own dedicated arm, never a table row.
# ⛔ AND NO SINGLE QUOTES IN A ROW — the target text sits inside a `'`-quoted assignment, so one `'`
# closes it and the row silently parses as something else (measured: the `env-bypass` row lost the
# quotes in its `printf` and reported "MUTATION SOURCE NOT FOUND" against text that was there). Use
# a `printf`-free anchor and double quotes in a replacement.
# ─────────────────────────────────────────────────────────────────────────────
MUTATIONS='
attempt-cap|max_attempts="${2:-}"|max_attempts=999999|arm_attempt_cap
ceiling-20pct|ceiling=$(( product_tokens * pct / 100 ))|ceiling=999999999999|arm_frozen
throttle-held|elif [ "$remaining" -lt "$est" ]; then|elif false; then|arm_held
breaker-open|if .open then "open" else "closed" end|"closed"|arm_breaker
fail-closed-unreadable|verdict="denied"; reason="ledger-unreadable"|verdict="allowed"; reason="ledger-unreadable"|arm_unreadable
no-product-basis|elif [ "$product_tokens" -eq 0 ]; then|elif false; then|arm_ceiling_arithmetic
unmeasured-held|elif [ "$unmeasured" -gt 0 ]; then|elif false; then|arm_unmeasured
append-failure|verdict="denied"; reason="append-failed"|verdict="allowed"; reason="append-failed"|arm_append_failure
env-bypass|ledger_file() { printf|ledger_file() { local o="${SPEND_GOVERNOR_LEDGER:-}"; [ -n "$o" ] && { printf "%s" "$o"; return 0; }; printf|arm_env_bypass
missing-ledger|LEDGER_STATE="UNREADABLE"; LEDGER_ROWS=""; return 0|LEDGER_STATE="EMPTY"; LEDGER_ROWS=""; return 0|arm_missing_ledger
attempt-cap-class|select((.class // "") == "remediation")|select(true)|arm_attempt_cap_class
invalid-row-type|all(.[]; (type == "object") and all(..;|all(.[]; true and all(..;|arm_invalid_ledger_rows
invalid-row-finite|or ((. == .) and (. < infinite) and (. > -infinite))|or true|arm_invalid_ledger_rows
unresolved-settle|append_unresolved_settle() {|append_unresolved_settle() { return 0;|arm_failed_settle_barrier
breaker-product-latch|elif ($row.class // "") != "remediation" then .|elif ($row.class // "") != "remediation" then {fails: 0, open: false}|arm_breaker_latch
settle-invalid-tokens|else "invalid-tokens" end|else "null" end|arm_failed_settle_barrier
settle-tokens-nonneg|def is_uint_safe: (. >= 0) and|def is_uint_safe: true and|arm_settle_token_bounds
settle-tokens-integer|def is_uint_safe: (. >= 0) and (. == floor) and|def is_uint_safe: (. >= 0) and true and|arm_settle_token_bounds
settle-tokens-max|def is_uint_safe: (. >= 0) and (. == floor) and (. <= $max);|def is_uint_safe: (. >= 0) and (. == floor);|arm_settle_token_bounds
settle-tokens-sum-product|if ! is_uint_sum_safe "$product_tokens"; then LEDGER_STATE="UNREADABLE"; product_tokens=0; fi|if false; then :; fi|arm_settle_token_bounds
settle-tokens-sum-remediation|if ! is_uint_sum_safe "$remedial_tokens"; then LEDGER_STATE="UNREADABLE"; remedial_tokens=0; fi|if false; then :; fi|arm_settle_token_bounds
ceiling-overflow|elif [ "$product_tokens" -gt $(( CEILING_NUMERATOR_LIMIT / pct )) ]; then|elif false; then|arm_settle_token_bounds
est-tokens-bound|is_uint_bound "$est"|is_uint "$est"|arm_settle_token_bounds
pct-leading-zero|case "$1" in 0) ;; [1-9]*) ;; *) return 1 ;; esac|:|arm_settle_token_bounds
settle-token-bound|if [ "$tokens" != "null" ] && ! is_uint_bound "$tokens"; then|if [ "$tokens" != "null" ] && ! is_uint "$tokens"; then|arm_settle_token_bounds
zero-normalize|if $s == 0 then 0 else|if false then 0 else|arm_settle_token_bounds
settle-jq-row-guard|if [ "$settle_row_ok" -eq 0 ]; then|if false; then|arm_settle_jq_guard
reset-jq-row-guard|if [ "$reset_row_ok" -eq 0 ]; then|if false; then|arm_reset_breaker_jq_guard
'

# A MODE mutation cannot be a text replacement, so it gets its own table. The claim it pins is the
# one that let P1-4 ship: "the bit is not load-bearing". This suite EXECs "$G", so dropping the bit
# on a copy MUST red an ordinary arm.
# Each row is: <name>|<chmod>|<the arm that must fail>.
MODE_MUTATIONS='
exec-bit|644|arm_attempt_cap
'

# Run one arm by name in a subshell so its counters do not leak.
run_arm_isolated() {
  local arm="$1"
  ( PASS=0; FAIL=0; FAILED_NAMES=""
    "$arm" >/dev/null 2>&1
    [ "$FAIL" -eq 0 ] )  # rc 0 = the arm passed
}

mutations_mode() {
  echo "=== MUTATION TABLE — each cap mutated; the matching arm MUST go RED ==="
  local tmp; tmp="$(mktemp -d)"
  local md_pass=0 md_fail=0
  local line name old new arm
  while IFS='|' read -r name old new arm; do
    [ -n "$name" ] || continue
    local mut="$tmp/gov-$name.sh"
    cp "$GOV" "$mut"
    # A literal, exact-text mutation. If the old text is ABSENT the mutation silently does nothing
    # and the table lies — so that is itself a failure.
    if ! grep -Fq -- "$old" "$mut"; then
      echo "  ✗ $name — MUTATION SOURCE NOT FOUND (the script changed under the table): $old"
      md_fail=$((md_fail+1)); continue
    fi
    # Portable exact-text replacement (no perl dependency): python3 is present on every box this
    # harness runs on, and it does not reinterpret the sed metacharacters in `$(( … ))`.
    python3 - "$mut" "$old" "$new" <<'PY' || { echo "  ✗ $name — replacement failed"; md_fail=$((md_fail+1)); continue; }
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
assert old in s, "old text absent"
open(p, 'w').write(s.replace(old, new, 1))
PY
    # Re-point the suite's $G at the MUTANT and run the arm. The arm must now FAIL.
    local saved_g="$G"; G="$mut"
    if run_arm_isolated "$arm"; then
      echo "  ✗ $name — mutated cap '$old' -> '$new' but $arm STILL PASSED (the arm does not test this cap)"
      md_fail=$((md_fail+1))
    else
      echo "  ✓ $name — $arm went RED as required"
      md_pass=$((md_pass+1))
    fi
    G="$saved_g"
    rm -f "$mut"
  done <<< "$MUTATIONS"

  # ── MODE MUTATIONS ──────────────────────────────────────────────
  local mname mmode marm
  while IFS='|' read -r mname mmode marm; do
    [ -n "$mname" ] || continue
    local mmut="$tmp/gov-mode-$mname.sh"
    cp "$GOV" "$mmut"
    chmod "$mmode" "$mmut"
    local saved="$G"; G="$mmut"
    if run_arm_isolated "$marm"; then
      echo "  ✗ $mname — mode $mmode but $marm STILL PASSED (the arm does not exercise the exec bit)"
      md_fail=$((md_fail+1))
    else
      echo "  ✓ $mname — $marm went RED as required (mode $mmode)"
      md_pass=$((md_pass+1))
    fi
    G="$saved"
    rm -f "$mmut"
  done <<< "$MODE_MUTATIONS"
  echo "---"
  echo "mutations: $md_pass red-as-required, $md_fail not-reproduced"
  rm -rf "$tmp"
  [ "$md_fail" -eq 0 ]
}

# ─────────────────────────────────────────────────────────────────────────────
if [ "${1:-}" = "--mutations" ]; then
  mutations_mode; exit $?
fi

echo "=== spend-governor.test.sh — the five verdicts, the two caps, and the false-pass class ==="
for a in arm_allowed arm_held arm_frozen arm_breaker arm_unreadable arm_attempt_cap \
         arm_ceiling_arithmetic arm_report arm_usage arm_ledger arm_reads_transcript_meter \
         arm_unmeasured arm_unattributed arm_append_failure arm_env_bypass arm_missing_ledger \
         arm_exec_bit arm_attempt_cap_class arm_invalid_ledger_rows arm_failed_settle_barrier \
         arm_breaker_latch arm_settle_token_bounds arm_settle_jq_guard \
         arm_reset_breaker_jq_guard; do
  "$a"
done

echo ""
echo "=== passing: $PASS   failing: $FAIL ==="
if [ "$FAIL" -ne 0 ]; then
  echo "FAILED:$FAILED_NAMES"
  exit 1
fi
echo "ALL GREEN"
echo ""
echo "Run the mutation table too (it is the arm set that proves the caps bite):"
echo "  bash $0 --mutations"
exit 0
