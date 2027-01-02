#!/usr/bin/env bash
# spend-governor.sh — ONE VERB: a dispatch is allowed, held, or denied on tokens already recorded
# (agent-infra#4336 Part C).
#
# ============================================================================
# WHAT THIS ENFORCES (the owner's policy table, #4336)
# ============================================================================
#   T1  re-run a flake · delete a prose pin                      auto
#   T2  relax an assertion                                       auto + logged
#   T3  fix product code                                         lane does it; the review
#                                                               attestation gate must pass
#   T4  change a CANONICAL PATH                                  ⛔ owner approval — the lane STOPS
#   T4b delete a product test with a surviving mutant            ⛔ prohibited
#
# ⛔ THIS FILE ENFORCES SPEND AND ATTEMPT CAPS ONLY. The tier classifier is a DIFFERENT change
# (#4336 Part C explicitly scopes the governor alone). Nothing here relaxes review (the T3
# attestation gate is `record-review.sh`, unchanged), nothing here relaxes the T4 owner gate, and
# nothing here can ever permit a T4b. This governor only ever ADDS a spend gate.
#
# ============================================================================
# ⛔ THE CRUX, MEASURED — the meter this spec NAMED does not exist, the one it needs does
# ============================================================================
# #4336 Part C said "the meter already exists, build no new instrument" and named
# `~/.pi/agent/audit/provider-failover.jsonl` `event="dispatch-outcome"` rows "beside the usage
# rows". Measured 2026-12-10 on this box:
#
#   * the 64 `dispatch-outcome` rows carry ZERO token-bearing fields (21 distinct keys, none a
#     token/usage/cost field);
#   * the `event="dispatch-usage"` rows it assumed were "beside them" have NEVER been written —
#     they are double-gated behind `TASK_USAGE_LEDGER=1`, which is unset on this box, so the
#     count is 0;
#   * TOKENS ARE NOT MISSING — they are in the child transcript at `message.usage.totalTokens`,
#     joinable from a row's `transcriptPath`. Coverage of the dispatches that actually ran is
#     **505 / 505 = 100 %** in a 24 h window (1,411,614,400 tokens).
#
# So the TOKEN meter exists (transcripts) and the LEDGER carries no tokens at all. This file reads
# the existing token meter and appends its own rows to the EXISTING ledger — it does not invent a
# second sink, and it does not invent a second token store.
#
# ⛔ WHAT CANNOT BE MEASURED, AND IS THEREFORE SAID OUT LOUD RATHER THAN PRINTED AS ZERO. A
# "remediation" dispatch is not attributable from any recorded field: `dispatchClass` is caller-
# declared via `TASK_DISPATCH_CLASS`, NO harness lane sets it (every row reads `"task"`), 43 of 64
# rows carry `branch: null`, and a transcript's session row carries only cwd/id/timestamp. That is
# why this governor takes `--class` and `--pr` AT DECISION TIME and RECORDS them: a pre-dispatch
# gate is told what it is gating. The consequence is honest and stated in `report`: THIS GOVERNOR
# CANNOT MEASURE THE PAST. It measures forward from its own first row, and `report` prints the
# coverage denominator beside the number so a thin window cannot read as a good one.
#
# ============================================================================
# THE TWO NESTED CAPS (tokens are the unit; wall-clock is never the unit)
# ============================================================================
#   (a) ATTEMPTS PER PR — `--max-attempts` (default 3). `lane-merge.sh` already holds a 10 FIX
#       round cap for ONE PR's merge loop (`LANE_MERGE_MAX_ROUNDS`, default 10). This widens that
#       discipline to the WHOLE loop: after N allowed remediation dispatches for one PR, the PR is
#       BROKEN and further dispatches for it are DENIED. A fourth attempt at the same PR is the
#       definition of the ratchet this epic exists to remove.
#   (b) A ROLLING 24 h GLOBAL CEILING — remediation tokens must stay <= `--ceiling-pct`
#       (default 20 %) of PRODUCT-WORK tokens in the same window. So remediation can never
#       dominate the runway BY CONSTRUCTION, not by anyone remembering to look.
#
#   Enforcement is IMMEDIATE and BEFORE the dispatch:
#       low       => HELD     (do not dispatch; the caller labels the blocked PR)
#       exhausted => DENIED   (FREEZE until the window rolls)
#   ⛔ NEVER "alert and continue". That is precisely what spends the runway, and it is why this
#   file's exit code is the gate. A governor that only prints is advisory.
#
# ============================================================================
# THE BREAKER — 3 consecutive remediation failures => OPEN => MANUAL RESET
# ============================================================================
# Three consecutive `settle --outcome failed|abandoned` rows for `--class remediation` open the
# breaker. While open, EVERY remediation dispatch is DENIED. ⛔ THERE IS NO AUTO-RECOVERY, and none
# may be added: an automatically-closing breaker is a loop that never ends, which is the exact
# failure this epic names.
#
#   MANUAL RESET (the documented command — the only way the breaker closes):
#       bash scripts/orchestrator-harness/spend-governor.sh reset-breaker \
#            --by <your-name> --reason '<why the loop is safe to resume>'
#
# The reset appends a `spend-governor-reset` row. Rows are APPEND-ONLY (#783): a reset never edits
# history, it adds the fact that a human closed the breaker, with their name and reason. Once open,
# the breaker stays latched across unrelated `product` settlements (and later remediation rows)
# until that reset; product rows neither close it nor break the consecutive failure count.
#
# ============================================================================
# FAIL-CLOSED, ALWAYS — and "unreadable" is not "empty"
# ============================================================================
#   * An UNREADABLE window (missing file inside an existing agent dir, a permission error, CRLF,
#     a parse failure, a row that is not a finite JSON OBJECT — top-level `null`, `NaN`,
#     `Infinity`, arrays/strings/numbers, nested non-finite values — a `spend-governor-settle` row
#     whose numeric `tokens` is not a non-negative safe integer (non-integral float, negative,
#     `1e308`, or above 2^53-1), or an unparseable / above 2^53-1 window token sum) => DENIED with
#     `reason=ledger-unreadable`. A governor whose meter reads 0 when it cannot read is a FALSE PASS
#     — the class this epic exists to remove. ⛔ A missing file inside an EXISTING `audit/` dir is
#     unreadable, not empty: the writer creates the directory and the file together, so a surviving
#     directory is the signature of a rotated or deleted ledger.
#   * A FAILED SETTLE PRESERVES AN UNRESOLVED-SPEND BARRIER. A `settle` that rejects a non-integer
#     or out-of-range token sum (e.g. an infinite transcript total or `--tokens` above 2^53-1) still
#     exits 2, but first appends an append-only unknown-spend row (`event:spend-governor-settle`,
#     `tokens:null`, `unresolved:true`). The next `decide` holds (`reason=unmeasured-spend`, exit 3)
#     for EVERY class until the window rolls — never reading the failed settlement as zero spend
#     and allowing.
#   * The decide knobs that feed arithmetic (`--ceiling-pct`, `--est-tokens`) are bounded to non-negative
#     safe integers <= 2^53-1 and reject leading-zero forms (usage error, exit 2).
#   * A ROW THAT `jq` COULD NOT BUILD IS NOT APPENDED (#5140). `settle` and `reset-breaker` capture
#     `jq -cn`'s exit status and require non-empty JSON before `append_row`: a failed row build exits 2
#     with an explicit stderr error and appends 0 bytes (never a blank ledger line + false exit 0).
#   * A DECISION THAT CANNOT BE RECORDED IS REFUSED. If the audit append fails (an unwritable ledger
#     is exactly the state a long unattended lane reaches) => DENIED `reason=append-failed`, NEVER
#     `allowed`. A cap that cannot count an attempt must not grant one: otherwise the per-PR bound
#     on the ratchet re-reads 0 forever and the loop is unbounded. "Alert and continue" is the arm
#     the spec forbids, and this file no longer has one.
#   * A READABLE window containing ZERO rows is genuinely zero spend => that is NOT unmeasurable,
#     and denying it forever would be an INERT gate (a gate that can never fire while it appears to
#     protect something). Product work with no remediation spend is allowed; remediation with no
#     product basis at all is denied (`no-product-basis`) because remediation may never be the
#     whole of the spend.
#   * A settle row whose CLASS is neither `product` nor `remediation` is EXCLUDED from both the
#     numerator and the denominator, and COUNTED (`unattributed=N`) on every audit line. It is never
#     absorbed: folding it into product would let unclassified spend RAISE the ceiling (a fail-open),
#     and silently dropping it would make remediation look cheap by construction (#4336 7576841116).
#   * A settle row with a KNOWN class but NO resolvable token sum (a transcript that exists and will
#     not parse, or no transcript recorded at all) is UNMEASURED: the gate returns `held` with
#     `reason=unmeasured-spend`, never `allowed` — the recorded decision, verbatim (#4336
#     7576841116). A dispatch that ran NO MODEL CALL is the one case that is a GENUINE 0: it is
#     recorded `tokens: 0` via `--no-model-call`, because that is a measurement, not a read gap.
#
# ============================================================================
# VERBS
# ============================================================================
#   decide   --pr N --class <remediation|product> [--est-tokens N] [--max-attempts N]
#            [--ceiling-pct N] [--quiet]
#              → one line: allowed|held|denied + reason + remaining budget
#              → exit 0 allowed · 3 held · 4 denied · 2 usage/environment error
#              → appends a `spend-governor` audit row (the audit line per decision)
#
#   settle   --dispatch-id ID --pr N --class <remediation|product>
#            --outcome <landed|failed|abandoned> --transcript <path> | --tokens N | --no-model-call
#            [--quiet]
#              → appends a `spend-governor-settle` row carrying the token sum read from the
#                EXISTING transcript meter (`message.usage.totalTokens`).
#              → `--no-model-call` records a GENUINE 0 (the dispatch ran no model call at all);
#                a transcript that exists but yields no usage records `null` (UNMEASURED), which
#                HOLDS the gate — the two are never conflated.
#              → exit 0 recorded · 2 usage error
#
#   reset-breaker --by NAME --reason TEXT
#              → appends a `spend-governor-reset` row; exit 0
#
#   report   [--window-hours N]
#              → the deciding number: TOKENS ON REMEDIATION PER LANDED PR, with the coverage
#                denominator printed beside it. Exit 0 always (a report, not a gate).
#
# ============================================================================
# RUN
#   bash scripts/orchestrator-harness/spend-governor.sh decide --pr 4336 --class remediation
#   bash scripts/orchestrator-harness/spend-governor.sh report
#
# TESTS
#   bash scripts/orchestrator-harness/spend-governor.test.sh

set -uo pipefail

# ---------------------------------------------------------------------------
# Identity of this file in the ledger, and where "the existing ledger" is.
# ---------------------------------------------------------------------------
readonly EV_DECIDE="spend-governor"
readonly EV_SETTLE="spend-governor-settle"
readonly EV_RESET="spend-governor-reset"

readonly EXIT_ALLOWED=0
readonly EXIT_USAGE=2
readonly EXIT_HELD=3
readonly EXIT_DENIED=4

readonly DEFAULT_MAX_ATTEMPTS=3
readonly DEFAULT_CEILING_PCT=20
# The estimate used when a caller passes no `--est-tokens`: the average cost of one dispatch on
# this box, measured 2026-12-10 (1,411,614,400 tokens / 505 dispatches). It is only used to decide
# "is the remaining budget LOW for one more dispatch", never to gate on its own.
readonly DEFAULT_EST_TOKENS=2795272
readonly DEFAULT_WINDOW_HOURS=24
# A spend-governor-settle row's numeric `tokens` must be a non-negative integer within jq's exact
# integer range (IEEE-754 doubles are exact only to 2^53-1). This rejects float, negative,
# scientific-notation-giant, and int64-overflow values at ledger read (fail closed), and keeps
# ceiling arithmetic representable.
readonly MAX_SAFE_UINT=9007199254740991
# product_tokens * pct must stay inside signed 64-bit before the /100: MAX_SAFE_UINT * 100.
readonly CEILING_NUMERATOR_LIMIT=900719925474099100

say_err() { printf 'spend-governor: %s\n' "$*" >&2; }

die_usage() { say_err "$*"; exit "$EXIT_USAGE"; }

# The agent dir: PI_CODING_AGENT_DIR is the pi contract (tests point it at a tmpdir, #783).
# ⛔ `HOME` is the fallback and NOT a second convention — same resolution order as the writer.
agent_dir() {
  local d="${PI_CODING_AGENT_DIR:-}"
  [ -n "$d" ] || d="${HOME:?HOME unset}/.pi/agent"
  printf '%s' "$d"
}

# The ledger is the EXISTING one. ⛔ No second sink (#783: a second sink fragments the join).
#
# ⛔ THERE IS NO ENV OVERRIDE, ON PURPOSE. A `SPEND_GOVERNOR_LEDGER` variable was shipped here and
# has been REMOVED. `SPEND_GOVERNOR_LEDGER=/tmp/empty.jsonl decide …` did not disable a gate — it
# RESET THE METER TO ZERO, turning `denied reason=frozen-budget-exhausted` into `allowed
# reason=no-spend-yet`. That is exactly the "disable it by ambient env" fail-open class AGENTS.md
# names, and it is worse than an off-switch because the governor still reports itself as gating.
# Nothing needed it: the suite is hermetic through `PI_CODING_AGENT_DIR` — the #783 contract, the
# same resolution order as the writer — so removing it costs zero test coverage.
ledger_file() { printf '%s/audit/provider-failover.jsonl' "$(agent_dir)"; }

# ---------------------------------------------------------------------------
# JSON helpers. `jq` is a hard dependency of every harness ledger reader; a box without it cannot
# read the ledger and therefore cannot allow a dispatch (fail closed).
# ---------------------------------------------------------------------------
need_jq() {
  command -v jq >/dev/null 2>&1 || {
    say_err 'jq is not on PATH — the ledger cannot be read, so nothing may be allowed (fail closed)'
    exit "$EXIT_DENIED"
  }
}

now_epoch() { date -u +%s; }

# ⛔ THE DATE SHIMS ARE THE REPO'S OWN (`scripts/lib/box.sh`), NOT A HAND-ROLLED `date -d`.
# `date -d` is GNU-only: on macOS it prints midnight today (or fails), which would turn an
# unreadable timestamp into a confident answer — and `check-portability-traps.sh` refuses the
# spelling outright. `box_epoch_to_iso` / `box_iso_to_epoch` probe the platform in the right
# order; using them keeps ONE implementation of the platform disagreement (#2046's rule).
BOX_LIB="$(dirname "${BASH_SOURCE[0]}")/../lib/box.sh"
# shellcheck source=../lib/box.sh
# The lib is optional for THIS file's verdicts: nothing here gates on a timestamp (rows carry an
# epoch integer; the ISO stamp is for human readers only). So a missing lib degrades the DISPLAY,
# never the gate — and `decide` still fails closed on its own ledger read.
if [ -r "$BOX_LIB" ]; then . "$BOX_LIB"; fi

iso_of() { if command -v box_epoch_to_iso >/dev/null 2>&1; then box_epoch_to_iso "$1" 2>/dev/null || printf ''; else printf ''; fi; }

is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

# Non-negative integer that jq represents exactly (2^53-1) and Bash can compare without wrapping.
is_uint_bound() {
  is_uint "${1:-}" || return 1
  case "$1" in 0) ;; [1-9]*) ;; *) return 1 ;; esac
  [ "${#1}" -le 16 ] && [ "$1" -le "$MAX_SAFE_UINT" ]
}

# Window token sums feed int64 subtraction/comparison and must stay exact in jq's double arithmetic:
# cap them at the same 2^53-1 exact-integer range as a settle row (plain decimal, never exponent).
is_uint_sum_safe() {
  is_uint_bound "${1:-}"
}

# ---------------------------------------------------------------------------
# Ledger reading — FAIL CLOSED. Three distinct outcomes, never conflated:
#   UNREADABLE   the file exists in an existing dir but cannot be parsed/opened
#   EMPTY        the file does not exist and its directory does not exist (fresh box) — genuinely
#                zero rows, not an error
#   OK           rows were read (possibly zero of the relevant event)
#
# ⛔ THE DISTINCTION IS THE WHOLE POINT. An unreadable ledger that reads as `allowed` is the
# false-PASS class. An EMPTY ledger that reads as `denied` is an inert gate: it would refuse every
# dispatch on a fresh box forever, including product work, and nobody would ever see it fire.
# ---------------------------------------------------------------------------
LEDGER_STATE=""
LEDGER_ROWS=""
read_ledger() {
  need_jq
  local f dir
  f="$(ledger_file)"
  dir="$(dirname "$f")"
  if [ ! -e "$f" ]; then
    if [ -d "$dir" ]; then
      # ⛔ MISSING INSIDE AN EXISTING audit/ DIR IS NOT A FRESH BOX. The writer creates the file and
      # the directory together on first append, so a surviving directory with an absent file is the
      # signature of a rotated, moved or hand-deleted ledger — and reading that as "zero rows" is a
      # claim about spend that may well have happened. A meter that reads 0 when it cannot read is
      # the FALSE PASS this epic exists to remove, so this is UNREADABLE, never EMPTY.
      # (This branch and the fresh-box branch below were byte-identical `EMPTY` — the distinction the
      # comment described was written and then dropped. Both prose promises already said `denied`.)
      LEDGER_STATE="UNREADABLE"; LEDGER_ROWS=""; return 0
    fi
    # Neither the file nor its directory exists: a genuinely fresh box. That IS a real absence of
    # rows, and denying it would make the gate INERT (it could never fire while appearing to protect).
    LEDGER_STATE="EMPTY"; LEDGER_ROWS=""; return 0
  fi
  if [ ! -r "$f" ]; then
    LEDGER_STATE="UNREADABLE"; return 0
  fi
  # A single malformed line must not be silently dropped (a dropped row is unmeasured spend).
  # `jq -c` over the whole file fails the read if ANY line fails to parse — fail closed.
  # Every row must also be a JSON OBJECT containing only FINITE numbers. A top-level `null`,
  # `NaN`, `Infinity`, array, string or number is not a ledger row; jq would otherwise normalize
  # `NaN` to `null` (and `Infinity` to a huge finite number) and the aggregates could read an
  # empty stream as zero spend — the exact fail-open this rejects. A nested non-finite value is
  # rejected too, before serialization can lose it. A spend-governor-settle row with numeric
  # `tokens` must also be a non-negative safe integer (>= 0, integral, <= MAX_SAFE_UINT): a float,
  # negative, 1e308, or int64-overflow value would crash or wrap downstream Bash arithmetic.
  # Guard clauses targeted by the mutation table avoid `|` and `'` so its `|`-delimited rows parse.
  local out
  if ! out="$(jq -c -s --argjson max "$MAX_SAFE_UINT" '
    def is_uint_safe: (. >= 0) and (. == floor) and (. <= $max);
    if all(.[]; (type == "object") and all(..; (type != "number") or ((. == .) and (. < infinite) and (. > -infinite))) and (if .event == "spend-governor-settle" and ((.tokens|type) == "number") then (.tokens | is_uint_safe) else true end))
    then .[] else error("invalid ledger row") end
  ' "$f" 2>/dev/null)"; then
    LEDGER_STATE="UNREADABLE"; return 0
  fi
  LEDGER_STATE="OK"; LEDGER_ROWS="$out"; return 0
}

# Sum a numeric field over rows matching a filter. Prints an integer.
ledger_sum() {
  local filter="$1" field="$2"
  printf '%s\n' "$LEDGER_ROWS" \
    | jq -rs "[.[] | select($filter) | (.${field} // 0) | tonumber? // 0] | add // 0" 2>/dev/null \
    || printf '0'
}

# ---------------------------------------------------------------------------
# Append one row. APPEND-ONLY (#783): this file has no update primitive on purpose.
# ⛔ It must be able to FAIL LOUDLY: a governor whose audit row silently vanishes is a governor
# whose cap counts nothing on the next read, which is an unbounded loop dressed as a gate.
# ---------------------------------------------------------------------------
append_row() {
  local json="$1" f dir
  f="$(ledger_file)"; dir="$(dirname "$f")"
  mkdir -p "$dir" 2>/dev/null || { say_err "cannot create $dir"; return 1; }
  printf '%s\n' "$json" >> "$f" || { say_err "cannot append to $f"; return 1; }
  return 0
}

jstr() { jq -Rn --arg v "${1:-}" '$v'; }
jnum() { if is_uint "${1:-}"; then printf '%s' "$1"; else printf 'null'; fi; }

# Record a FAILED settle as an append-only unknown-spend row in the SAME ledger (#783 one-file
# rule). A settle that rejects its token sum still means the dispatch spent tokens; returning 2
# without recording anything leaves the next `decide` reading zero spend and allowing — fail open.
# The row is a normal `spend-governor-settle` row with `tokens:null` (UNMEASURED) plus
# `unresolved:true` and `reason:"settle-failed"`, so it is counted by `window_unmeasured` and
# additionally holds every class via `window_unresolved`.
append_unresolved_settle() {
  local did="$1" pr="$2" cls="$3" outcome="$4" transcript="$5" now row
  now="$(now_epoch)"
  row="$(jq -cn \
    --arg ts "$(iso_of "$now")" --argjson epoch "$now" \
    --arg did "$did" --arg pr "$pr" --arg cls "$cls" --arg outcome "$outcome" \
    --arg transcript "${transcript:-}" \
    '{ts:$ts, epoch:$epoch, event:"spend-governor-settle", dispatchId:$did, pr:$pr,
      class:$cls, outcome:$outcome, tokens:null, transcript:$transcript,
      noModelCall:false, unresolved:true, reason:"settle-failed"}')" || return 1
  [ -n "$row" ] || return 1
  append_row "$row"
}

# ---------------------------------------------------------------------------
# Window arithmetic. Everything is a sum over rows we already write; nothing is a new instrument.
# ---------------------------------------------------------------------------
# Tokens attributed to a class inside the rolling window. Prints "<tokens> <rows>" for valid reads,
# or the non-numeric sentinel "jqerr 0" on a jq failure so the sum guard fails closed.
# ⛔ ONLY numeric token sums are added. An earlier iteration added the COUNT of unmeasured rows to
# the token total — a units bug (one row "cost" one token), caught by reading the arithmetic rather
# than the verdict. Unmeasured rows are now their own counted quantity (`window_unmeasured`) and
# they HOLD the gate; they are never silently charged 0 and never charged a row count.
window_tokens() {
  local cls="$1" since_epoch="$2"
  printf '%s\n' "$LEDGER_ROWS" | jq -rs --arg cls "$cls" --argjson since "$since_epoch" '
    [ .[]
      | select(.event == "spend-governor-settle")
      | select((.class // "") == $cls)
      | select((.epoch // 0) >= $since)
    ] as $rows
    | (($rows | map(select((.tokens|type) == "number") | .tokens) | add) // 0) as $s
    | (if $s == 0 then 0 else ($s | floor) end) as $num
    | "\($num) \($rows|length)"
  ' 2>/dev/null || printf 'jqerr 0'
}

# Settle rows with a KNOWN class but NO numeric token sum — the meter could not be read. These HOLD
# the gate (`reason=unmeasured-spend`), because a dispatch whose spend is unknown cannot be shown to
# be affordable. #4336 7576841116: "a transcript that exists but cannot be parsed is `held`, never
# `allowed`".
window_unmeasured() {
  local since_epoch="$1"
  printf '%s\n' "$LEDGER_ROWS" | jq -rs --argjson since "$since_epoch" '
    [ .[] | select(.event == "spend-governor-settle")
          | select((.epoch // 0) >= $since)
          | select((.tokens|type) != "number")
          | select((.class // "") == "product" or (.class // "") == "remediation") ] | length
  ' 2>/dev/null || printf '0'
}

# Failed settlements recorded as unresolved-spend barriers. Counted within the same rolling window
# so the next decision HOLDS (`reason=unmeasured-spend`, exit 3) for EVERY class until the window
# rolls, instead of reading the failed settlement as zero spend. A jq failure here is treated as
# one unresolved row rather than zero (fail closed).
window_unresolved() {
  local since_epoch="$1"
  printf '%s\n' "$LEDGER_ROWS" | jq -rs --argjson since "$since_epoch" '
    [ .[] | select(.event == "spend-governor-settle")
          | select((.epoch // 0) >= $since)
          | select(.unresolved == true) ] | length
  ' 2>/dev/null || printf '1'
}

# Settle rows carrying NO usable class attribution. EXCLUDED from the numerator and the denominator,
# and COUNTED so the exclusion is visible (#4336 7576841116: "excluded from the numerator and COUNTED
# in the audit line (`unattributed=N`)"). ⛔ Never folded into product.
window_unattributed() {
  local since_epoch="$1"
  printf '%s\n' "$LEDGER_ROWS" | jq -rs --argjson since "$since_epoch" '
    [ .[] | select(.event == "spend-governor-settle")
          | select((.epoch // 0) >= $since)
          | select((.class // "") != "product" and (.class // "") != "remediation") ] | length
  ' 2>/dev/null || printf '0'
}

# How many remediation dispatches this PR has already been ALLOWED (the attempt cap's counter).
# ⛔ Counted over ALL time for the PR, not the window: "3 attempts per PR" is a per-PR lifetime
# bound on the ratchet, and a window that let the count reset every 24 h would be a loop that
# restarts itself daily — the endless-loop failure this epic exists to remove.
# ⛔ AND IT COUNTS ANYTHING ELSE EXCEPT A REMEDIATION ALLOWANCE (`.class == "remediation"`). The cap
# is the remediation budget: without the class filter, three ordinary PRODUCT allowances for a PR
# consumed it, so a PR that had never had a remediation dispatch read `denied pr-attempt-cap`. That
# is the fail-closed direction, but it means the documented semantics and the implementation were
# different things, and it silently starved remediation on busy PRs.
attempts_for_pr() {
  local pr="$1"
  printf '%s\n' "$LEDGER_ROWS" | jq -rs --arg pr "$pr" '
    [ .[] | select(.event == "spend-governor")
          | select((.pr // "") == $pr)
          | select((.class // "") == "remediation")
          | select((.verdict // "") == "allowed") ] | length
  ' 2>/dev/null || printf '0'
}

# Is the breaker open? 3 consecutive remediation failures SINCE THE LAST RESET, read in FILE ORDER
# (the ledger is append-only, so file order IS chronological order — this is why a reset written in
# the same epoch-second as the failure it answers still closes the breaker, which an epoch
# comparison alone cannot express).
#
# ⛔ There is NO auto-recovery anywhere in this function. It only ever reports `open` or `closed`;
# the only transition to `closed` is a `spend-governor-reset` row, which only a human writes via
# `reset-breaker` with `--by` and `--reason`. An auto-closing breaker is a loop that never ends.
breaker_state() {
  printf '%s\n' "$LEDGER_ROWS" | jq -rs '
    [ .[] | select((.event == "spend-governor-settle") or (.event == "spend-governor-reset")) ]
    | reduce .[] as $row
        ( {fails: 0, open: false};
          if $row.event == "spend-governor-reset" then
            {fails: 0, open: false}
          elif ($row.class // "") != "remediation" then .
          elif (($row.outcome // "") == "failed" or ($row.outcome // "") == "abandoned") then
            (.fails + 1) as $f | {fails: $f, open: (.open or ($f >= 3))}
          elif .open then .
          else
            {fails: 0, open: false}
          end )
    | if .open then "open" else "closed" end
  ' 2>/dev/null || printf 'open'
}

# ---------------------------------------------------------------------------
# `decide` — the one verb. Everything else feeds it or explains it.
# ---------------------------------------------------------------------------
cmd_decide() {
  local pr="" cls="" est="" max_attempts="$DEFAULT_MAX_ATTEMPTS" pct="$DEFAULT_CEILING_PCT" quiet=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --pr)           pr="${2:-}"; shift 2 ;;
      --class)        cls="${2:-}"; shift 2 ;;
      --est-tokens)   est="${2:-}"; shift 2 ;;
      --max-attempts) max_attempts="${2:-}"; shift 2 ;;
      --ceiling-pct)  pct="${2:-}"; shift 2 ;;
      --quiet)        quiet=1; shift ;;
      *) die_usage "decide: unknown argument '$1'" ;;
    esac
  done
  [ -n "$pr" ]  || die_usage 'decide: --pr is required'
  [ -n "$cls" ] || die_usage 'decide: --class is required'
  case "$cls" in remediation|product) ;; *) die_usage "decide: --class must be remediation or product (got '$cls')" ;; esac
  { is_uint "$max_attempts" && [ "$max_attempts" -ge 1 ]; } || die_usage 'decide: --max-attempts must be a positive integer'
  is_uint_bound "$pct" || die_usage 'decide: --ceiling-pct must be a non-negative integer'
  [ -n "$est" ] || est="$DEFAULT_EST_TOKENS"
  is_uint_bound "$est" || die_usage 'decide: --est-tokens must be a non-negative integer'

  local now since
  now="$(now_epoch)"
  since=$(( now - DEFAULT_WINDOW_HOURS * 3600 ))

  read_ledger

  local verdict reason product_tokens remedial_tokens unattrib unmeasured unresolved ceiling remaining coverage attempts breaker attribution
  local pt rt
  coverage="ledger-${LEDGER_STATE}"
  # The class is DECLARED by the caller, not inferred: a name/prefix heuristic is explicitly not an
  # acceptable primary classifier (#4336 7576841116), so the line always says how it knows.
  attribution="declared"
  product_tokens=0; remedial_tokens=0

  if [ "$LEDGER_STATE" != "UNREADABLE" ]; then
    pt="$(window_tokens product "$since")";     product_tokens="${pt%% *}"
    rt="$(window_tokens remediation "$since")"; remedial_tokens="${rt%% *}"
    # A window token sum outside the exact-integer 2^53-1 bound (e.g. jq serialized a huge sum
    # in scientific notation or the jqerr sentinel) cannot enter Bash arithmetic: fail closed.
    if ! is_uint_sum_safe "$product_tokens"; then LEDGER_STATE="UNREADABLE"; product_tokens=0; fi
    if ! is_uint_sum_safe "$remedial_tokens"; then LEDGER_STATE="UNREADABLE"; remedial_tokens=0; fi
  fi

  # ── FAIL CLOSED on an unreadable ledger. Never `allowed`, for ANY class. ──────────────────
  if [ "$LEDGER_STATE" = "UNREADABLE" ]; then
    verdict="denied"; reason="ledger-unreadable"; remaining="unknown"
    product_tokens=0; remedial_tokens=0; unattrib=0; unmeasured=0; unresolved=0; ceiling=0; attempts=0; breaker="unknown"
    coverage="ledger-UNREADABLE"
  else
    # ⛔ These two are COUNTS, never token amounts. Folding either into the token total is the units
    # bug an earlier iteration carried (one unmeasured row charged as exactly one token).
    unmeasured="$(window_unmeasured "$since")"
    unresolved="$(window_unresolved "$since")"
    unattrib="$(window_unattributed "$since")"
    # `remedial_tokens` stays a TOKEN sum. Unmeasured spend is not guessed into it — it HOLDS.
    # ⛔ Guard the multiply before Bash evaluates it: signed 64-bit multiplication wraps silently,
    # and a wrapped ceiling could lift or invert the remediation cap. When product_tokens * pct
    # would exceed the safe numerator limit, saturate at MAX_SAFE_UINT (strictly <= true ceiling,
    # so a decision made from it can never be more permissive than the exact arithmetic).
    if [ "$pct" -eq 0 ] || [ "$product_tokens" -eq 0 ]; then
      ceiling=0
    elif [ "$product_tokens" -gt $(( CEILING_NUMERATOR_LIMIT / pct )) ]; then
      ceiling="$MAX_SAFE_UINT"
    else
      ceiling=$(( product_tokens * pct / 100 ))
    fi
    remaining=$(( ceiling - remedial_tokens ))
    attempts="$(attempts_for_pr "$pr")"
    breaker="$(breaker_state)"

    if [ "$breaker" = "open" ]; then
      verdict="denied"; reason="breaker-open"
    elif [ "$unresolved" -gt 0 ]; then
      # A failed settle recorded unresolved spend. Hold EVERY class until the window rolls so
      # the next dispatch can never read the failed settlement as zero spend and allow.
      verdict="held"; reason="unmeasured-spend"
    elif [ "$cls" = "product" ]; then
      # Product work is not throttled by the remediation ceiling (the ceiling bounds REMEDIATION).
      # The attempt cap and the breaker still apply — those bound the loop, not the class.
      if [ "$attempts" -ge "$max_attempts" ]; then
        verdict="denied"; reason="pr-attempt-cap"
      else
        verdict="allowed"; reason="product-work"
      fi
    elif [ "$attempts" -ge "$max_attempts" ]; then
      verdict="denied"; reason="pr-attempt-cap"
    elif [ "$product_tokens" -eq 0 ] && [ "$remedial_tokens" -eq 0 ] && [ "$unmeasured" -eq 0 ]; then
      # A readable window with no spend at all: nothing to compare, nothing spent. Denying here
      # would make the gate INERT on a fresh box (it could never fire while appearing to protect).
      verdict="allowed"; reason="no-spend-yet"
    elif [ "$product_tokens" -eq 0 ]; then
      # Remediation with NO product-work basis: remediation may never be the whole of the spend.
      verdict="denied"; reason="no-product-basis"
    elif [ "$remaining" -le 0 ]; then
      verdict="denied"; reason="frozen-budget-exhausted"
    elif [ "$unmeasured" -gt 0 ]; then
      # ⛔ THE RECORDED DECISION (#4336 7576841116): "a transcript that exists but cannot be parsed
      # is `held`, never `allowed`." Spend we could not measure cannot be shown to be affordable, so
      # the gate throttles rather than allowing on an incomplete meter.
      verdict="held"; reason="unmeasured-spend"
    elif [ "$remaining" -lt "$est" ]; then
      verdict="held"; reason="throttled-low-budget"
    else
      verdict="allowed"; reason="under-budget"
    fi
  fi

  # ⛔ THE APPEND IS PART OF THE VERDICT. A decision this governor cannot RECORD is not one it may
  # HONOUR: if the append fails the row never exists, so `attempts_for_pr` re-reads the SAME count on
  # the next call and the per-PR cap — the structural bound on the ratchet — never advances. Measured
  # against the pre-fix code with `<agent>/audit` made a regular file (also the shape of a permissions
  # fault or a full disk) and a 3-attempt cap: attempts 1..6 for ONE PR all read `allowed …
  # attempts=0/3`, exit 0 — six dispatches for one PR. `say_err` + fall-through is the "alert and
  # continue" arm the spec forbids, so a failed append FREEZES (`denied reason=append-failed`) and
  # `allowed` is returned from NO class. The row is built and validated BEFORE the append so a jq
  # failure is a freeze too, rather than a blank line that would poison every later read.
  local row="" append_ok=0 write_row=1
  # ⛔ AN UNREADABLE WINDOW IS NEVER APPENDED TO. Appending here would CREATE the missing ledger (so
  # the very next read is "fine" while the spend it recorded is gone) or push one more line into a
  # corrupt one. Denying a single call and then silently allowing is exactly the fail-open this arm
  # exists for, so the freeze must OUTLIVE the call: the ledger was deleted, rotated or damaged, and
  # a human restores it. (Denials are not the cap's currency anyway — `attempts_for_pr` counts
  # allowed rows — so nothing is lost by not writing here, and the diagnostic stays visible.)
  [ "$LEDGER_STATE" = "UNREADABLE" ] && write_row=0
  if [ "$write_row" -eq 1 ]; then
    row="$(jq -cn \
      --arg ts "$(iso_of "$now")" --argjson epoch "$now" \
      --arg pr "$pr" --arg cls "$cls" --arg verdict "$verdict" --arg reason "$reason" \
      --argjson remaining "$( [ "$remaining" = "unknown" ] && printf 'null' || printf '%s' "$remaining" )" \
      --argjson ceiling "$ceiling" --argjson remediation "$remedial_tokens" \
      --argjson product "$product_tokens" --argjson unattributed "$unattrib" \
      --argjson unmeasured "$unmeasured" --argjson attempts "$attempts" \
      --argjson max_attempts "$max_attempts" --arg breaker "$breaker" \
      --arg attribution "$attribution" --arg coverage "$coverage" \
      '{ts:$ts, epoch:$epoch, event:"spend-governor", pr:$pr, class:$cls, verdict:$verdict,
        reason:$reason, remaining:$remaining, ceiling:$ceiling, remediation_tokens:$remediation,
        product_tokens:$product, unattributed:$unattributed, unmeasured:$unmeasured,
        attempts:$attempts, max_attempts:$max_attempts, breaker:$breaker,
        attribution:$attribution, coverage:$coverage}')" 2>/dev/null && [ -n "$row" ] && append_ok=1
    if [ "$append_ok" -eq 1 ]; then
      append_row "$row" || append_ok=0
    fi
    if [ "$append_ok" -eq 0 ]; then
      say_err 'decide: the ledger append FAILED — this decision is UNRECORDED, so it is REFUSED (a cap that cannot count an attempt must not grant one)'
      verdict="denied"; reason="append-failed"
    fi
  fi

  # ── THE AUDIT LINE — one per decision, with the reason and the REMAINING budget. ──────────
  # Built AFTER the append attempt, so it reports the verdict that is actually returned.
  local remaining_str
  if [ "$remaining" = "unknown" ]; then remaining_str="unknown"; else remaining_str="$remaining"; fi
  local line
  line="$(printf '%s pr=%s class=%s reason=%s remaining=%s ceiling=%s remediation=%s product=%s unattributed=%s unmeasured=%s attempts=%s/%s breaker=%s attribution=%s window=%sh coverage=%s' \
    "$verdict" "$pr" "$cls" "$reason" "$remaining_str" "$ceiling" \
    "$remedial_tokens" "$product_tokens" "$unattrib" "$unmeasured" "$attempts" "$max_attempts" \
    "$breaker" "$attribution" "$DEFAULT_WINDOW_HOURS" "$coverage")"

  [ "$quiet" -eq 1 ] || printf '%s\n' "$line"

  case "$verdict" in
    allowed) exit "$EXIT_ALLOWED" ;;
    held)    exit "$EXIT_HELD" ;;
    denied)  exit "$EXIT_DENIED" ;;
  esac
}

# ---------------------------------------------------------------------------
# `settle` — record what a finished dispatch SPENT, read from the EXISTING token meter.
# ---------------------------------------------------------------------------
cmd_settle() {
  local did="" pr="" cls="" outcome="" transcript="" tokens="" no_model_call=0 quiet=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --dispatch-id)  did="${2:-}"; shift 2 ;;
      --pr)           pr="${2:-}"; shift 2 ;;
      --class)        cls="${2:-}"; shift 2 ;;
      --outcome)      outcome="${2:-}"; shift 2 ;;
      --transcript)   transcript="${2:-}"; shift 2 ;;
      --tokens)       tokens="${2:-}"; shift 2 ;;
      --no-model-call) no_model_call=1; shift ;;
      --quiet)        quiet=1; shift ;;
      *) die_usage "settle: unknown argument '$1'" ;;
    esac
  done
  [ -n "$did" ] || die_usage 'settle: --dispatch-id is required'
  [ -n "$cls" ] || die_usage 'settle: --class is required'
  case "$cls" in remediation|product) ;; *) die_usage 'settle: --class must be remediation or product' ;; esac
  [ -n "$outcome" ] || die_usage 'settle: --outcome is required'
  case "$outcome" in landed|failed|abandoned) ;; *) die_usage 'settle: --outcome must be landed|failed|abandoned' ;; esac
  if [ "$no_model_call" -eq 1 ] && { [ -n "$tokens" ] || [ -n "$transcript" ]; }; then
    die_usage 'settle: --no-model-call is exclusive of --tokens/--transcript (a no-model-call row has no meter to read)'
  fi

  need_jq
  # ── THE THREE OUTCOMES OF A SETTLE, and they are NOT interchangeable (#4336 7576841116): ───
  #   (1) a usable token sum           → `tokens: <n>`
  #   (2) a KNOWN class, no usable sum → `tokens: null` = UNMEASURED → `decide` returns `held`
  #       (a transcript that exists and will not parse, or one that yields no usage)
  #   (3) `--no-model-call`            → `tokens: 0` = a GENUINE zero. "A row with no transcript and
  #       a no-model-call reason is a genuine 0, not a read failure." Recording it as null instead
  #       would hold the gate forever on spend that provably did not happen; recording an UNMEASURED
  #       row as 0 would read as "this dispatch was free" and silently under-count the numerator.
  if [ "$no_model_call" -eq 1 ]; then
    tokens="0"
  elif [ -z "$tokens" ] && [ -n "$transcript" ]; then
    local inner=""
    if [ -f "$transcript" ]; then
      inner="$transcript"
    elif [ -d "$transcript" ]; then
      inner="$(find "$transcript" -name '*.jsonl' -type f 2>/dev/null | head -1)"
    fi
    # ⛔ A transcript PATH that does not resolve is NOT a genuine 0 — it is an unsuccessful read,
    # so it stays null (unmeasured). Only `--no-model-call` asserts that no model call ever ran.
    if [ -n "$inner" ] && [ -f "$inner" ]; then
      tokens="$(jq -sr '
        [.[] | select(.type=="message" and .message.usage!=null)
             | .message.usage.totalTokens | select(. != null)] as $vals
        | if ($vals | length) == 0 then "null"
          elif ($vals | all(type == "number" and (. == .) and (. < infinite) and (. > -infinite) and . >= 0 and . == floor))
               and (($vals | add) | (. == .) and (. < infinite) and (. > -infinite)) then
            ($vals | add | tostring)
          else "invalid-tokens" end
      ' "$inner" 2>/dev/null)"
      [ "$tokens" = "null" ] && tokens=""
    fi
  fi
  [ -n "$tokens" ] || tokens="null"
  if [ "$tokens" != "null" ] && ! is_uint_bound "$tokens"; then
    # A settle that cannot accept its token sum must still record that spend is UNRESOLVED,
    # or the next decide reads no row and allows. The usage exit stays 2. The reader rejects
    # tokens above MAX_SAFE_UINT, so the writer must route those to this barrier too rather
    # than appending a row that makes the append-only ledger permanently unreadable.
    if ! append_unresolved_settle "$did" "$pr" "$cls" "$outcome" "$transcript"; then
      say_err "settle: token sum is not a non-negative safe integer ('$tokens') and the unresolved-spend barrier could NOT be recorded"
      exit "$EXIT_USAGE"
    fi
    say_err "settle: token sum is not a non-negative safe integer ('$tokens') — recorded an unresolved-spend barrier (tokens:null, unresolved:true)"
    exit "$EXIT_USAGE"
  fi

  local now row row_rc=0 settle_row_ok=1
  now="$(now_epoch)"
  # ⛔ COMMAND SUBSTITUTION DISCARDS jq's EXIT STATUS (#5140): `append_row "$(jq -cn ...)"` would
  # append a BLANK LINE and return 0 when jq failed (the ledger is then permanently unreadable and
  # the settle reported success). Capture the status and the payload, and require BOTH a zero exit
  # and non-empty JSON before `append_row` — the same fail-closed shape as append_unresolved_settle.
  row="$(jq -cn \
      --arg ts "$(iso_of "$now")" --argjson epoch "$now" \
      --arg did "$did" --arg pr "$pr" --arg cls "$cls" --arg outcome "$outcome" \
      --argjson tokens "$( [ "$tokens" = "null" ] && printf 'null' || printf '%s' "$tokens" )" \
      --arg transcript "${transcript:-}" --argjson no_model_call "$no_model_call" \
      '{ts:$ts, epoch:$epoch, event:"spend-governor-settle", dispatchId:$did, pr:$pr,
        class:$cls, outcome:$outcome, tokens:$tokens, transcript:$transcript,
        noModelCall: ($no_model_call == 1)}')" || row_rc=$?
  if [ "$row_rc" -ne 0 ]; then settle_row_ok=0; fi
  if [ -z "$row" ]; then settle_row_ok=0; fi
  if [ "$settle_row_ok" -eq 0 ]; then
    say_err "settle: the ledger row could NOT be built (jq exit status $row_rc, row ${row:+non-}empty) — this dispatch's spend is UNRECORDED"
    exit "$EXIT_USAGE"
  fi
  append_row "$row" \
    || { say_err "settle: the ledger append failed — this dispatch's spend is UNRECORDED"; exit "$EXIT_USAGE"; }

  [ "$quiet" -eq 1 ] || printf 'settled pr=%s class=%s outcome=%s tokens=%s\n' "$pr" "$cls" "$outcome" "$tokens"
  exit 0
}

# ---------------------------------------------------------------------------
# `reset-breaker` — the ONLY way the breaker closes. No auto-recovery exists, by design.
# ---------------------------------------------------------------------------
cmd_reset_breaker() {
  local by="" reason=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --by)     by="${2:-}"; shift 2 ;;
      --reason) reason="${2:-}"; shift 2 ;;
      *) die_usage "reset-breaker: unknown argument '$1'" ;;
    esac
  done
  [ -n "$by" ]     || die_usage 'reset-breaker: --by is required (a reset is attributable to a human)'
  [ -n "$reason" ] || die_usage 'reset-breaker: --reason is required (state why the loop is safe to resume)'

  local now row row_rc=0 reset_row_ok=1
  now="$(now_epoch)"
  # ⛔ Same command-substitution trap as `cmd_settle` (#5140): a failed jq would append a blank
  # line and exit 0 while the breaker stayed open and NO reset row was recorded.
  row="$(jq -cn \
      --arg ts "$(iso_of "$now")" --argjson epoch "$now" --arg by "$by" --arg reason "$reason" \
      '{ts:$ts, epoch:$epoch, event:"spend-governor-reset", by:$by, reason:$reason}')" || row_rc=$?
  if [ "$row_rc" -ne 0 ]; then reset_row_ok=0; fi
  if [ -z "$row" ]; then reset_row_ok=0; fi
  if [ "$reset_row_ok" -eq 0 ]; then
    say_err "reset-breaker: the ledger row could NOT be built (jq exit status $row_rc, row ${row:+non-}empty) — the breaker is STILL OPEN and no reset was recorded"
    exit "$EXIT_USAGE"
  fi
  append_row "$row" \
    || { say_err 'reset-breaker: the ledger append failed — the breaker is STILL OPEN'; exit "$EXIT_USAGE"; }

  printf 'breaker-reset by=%s\n' "$by"
  exit 0
}

# ---------------------------------------------------------------------------
# `report` — THE DECIDING NUMBER: tokens on remediation PER LANDED PR.
# ⛔ If it is not falling over two weeks, the answer is to THROTTLE DOWN, never to tune up.
# ---------------------------------------------------------------------------
cmd_report() {
  local window_hours="$DEFAULT_WINDOW_HOURS"
  while [ $# -gt 0 ]; do
    case "$1" in
      --window-hours) window_hours="${2:-}"; shift 2 ;;
      *) die_usage "report: unknown argument '$1'" ;;
    esac
  done
  is_uint "$window_hours" || die_usage 'report: --window-hours must be a non-negative integer'

  need_jq
  read_ledger
  if [ "$LEDGER_STATE" = "UNREADABLE" ]; then
    # A report over an unreadable ledger says so. It NEVER prints 0-per-PR as if it were good.
    printf 'remediation-tokens-per-landed-pr=UNMEASURABLE reason=ledger-unreadable\n'
    exit 0
  fi

  local now since
  now="$(now_epoch)"; since=$(( now - window_hours * 3600 ))

  printf '%s\n' "$LEDGER_ROWS" | jq -rs --argjson since "$since" --argjson hours "$window_hours" '
    [ .[] | select(.event == "spend-governor-settle") | select((.epoch // 0) >= $since) ] as $s
    | [ $s[] | select((.class // "") == "remediation") ] as $r
    | [ $r[] | select((.outcome // "") == "landed") ] as $landed
    | [ $r[] | select((.tokens|type) == "number") | .tokens ] as $num
    | ($num | add // 0) as $spent
    | ($r | length) as $rrows
    | ($num | length) as $measurable
    | ($landed | map(.pr) | unique | length) as $landed_prs
    | ($rrows - $measurable) as $unmeasured
    | ([ $s[] | select((.class // "") != "product" and (.class // "") != "remediation") ] | length) as $unattributed
    | ( if $landed_prs > 0 then ($spent / $landed_prs) else null end ) as $per_pr
    # ⛔ THE HONESTY LINE. When a dispatch has no resolvable token sum, the reported figure is a
    # LOWER BOUND, never the whole story — so it says so on the same line rather than letting a
    # reader conclude the number is falling (the exact mis-read this metric exists to prevent).
    # `unattributed=` is the count of rows whose CLASS could not be established: they are excluded
    # from this numerator AND from the product denominator, and the exclusion is printed (#4336
    # 7576841116), so the number is never read as covering spend it never saw.
    | "remediation-tokens-per-landed-pr=\( if $per_pr == null then "n/a (0 landed PRs in window)" else ($per_pr|floor|tostring) end )"
      + " window=\($hours)h"
      + " remediation_tokens=\($spent)"
      + " landed_prs=\($landed_prs)"
      + " remediation_dispatches=\($rrows)"
      + " token_measurable=\($measurable)/\($rrows)"
      + " unattributed=\($unattributed)"
      + ( if $unmeasured > 0
          then " NOTE=\($unmeasured) remediation dispatches have no resolvable token sum, so the true figure is >= this one; the metric is NOT complete until token_measurable == remediation_dispatches"
          else "" end )
      + ( if $unattributed > 0
          then " NOTE=\($unattributed) settle rows carry no usable class, so they are excluded from BOTH the numerator and the product denominator; until the dispatch site populates dispatchClass the 20%-of-product ceiling is computed only over governor-visible work"
          else "" end )
  ' 2>/dev/null || printf 'remediation-tokens-per-landed-pr=UNMEASURABLE reason=parse-failure\n'

  exit 0
}

# ---------------------------------------------------------------------------
main() {
  [ $# -ge 1 ] || die_usage 'usage: spend-governor.sh <decide|settle|reset-breaker|report> [args]'
  local verb="$1"; shift
  case "$verb" in
    decide)        cmd_decide "$@" ;;
    settle)        cmd_settle "$@" ;;
    reset-breaker) cmd_reset_breaker "$@" ;;
    report)        cmd_report "$@" ;;
    -h|--help|help) awk 'NR>1 && /^set -uo pipefail$/ { exit } NR>1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) die_usage "unknown verb '$verb' (decide|settle|reset-breaker|report)" ;;
  esac
}

main "$@"
