#!/usr/bin/env bash
# brief-gate.sh — THE research contract a brief must satisfy, and the ONE place it is decided
# (agent-infra#2258).
#
# WHY THIS FILE EXISTS. "Research first" was mandated in `AGENTS.md` and in the orchestrator's prose
# and existed NOWHERE on the dispatch path, so a brief written without it dispatched a lane that
# could not know it had skipped the pass. Measured, twice in one day: a lane re-derived a root the
# tracker already held (the Postgres record migration was already decomposed across #7879 / #5086 /
# #5090 / #8607), and a lane opened a DUPLICATE PR (#2247 vs #2250 for the same three fixes). Both
# were brief defects, not lane defects. A rule that lives only in the dispatcher's memory is
# exactly as strong as the weakest dispatcher — the argument this tree already made for the load gate
# (`spawn-gate.sh`, #1884) and for the reviewer disclosure (`reviewer-preflight.sh`, #2148).
#
# #2148 IS THE PRECEDENT, and this file follows it deliberately: a section that makes the requirement
# impossible to omit from the BRIEF, plus a fail-closed check so a brief that lacks it never reaches
# an agent. The difference is where the check bites. #2148 discloses; this one REFUSES.
#
# ── THE SCHEMA ───────────────────────────────────────────────────────────────────────────────────
# A brief passes iff it carries, as plain markdown:
#
#   1. a `RESEARCH FIRST` heading (`## RESEARCH FIRST`, any case, any `#` depth), and INSIDE that
#      section (subsections allowed, the section ends at the next heading of the same or shallower
#      depth):
#        INTERNAL: <non-empty>   what this repo/tracker already holds
#        EXTERNAL: <non-empty>   what is looked up outside it
#        RUNG: <1|2|3> — <tool>  which rung of the research ladder, and the tool it names
#   2. ANYWHERE in the brief:
#        CONTRADICTION TEST: <non-empty>   whether a RECORDED DECISION covers the work
#   3. FOR THE `reviewer` ROLE AT ROUND >= 4 ONLY (agent-infra#3441), and INSIDE the research section
#      like INTERNAL/EXTERNAL/RUNG (subsections allowed; a line under an unrelated heading does not
#      count — round-3 review, P2: the validator enforced this while the schema did not say it):
#        COMPARABLES: <non-empty>   what comparable / competitor implementations do for the mechanism
#      A SEPARATE label, not a word inside EXTERNAL — see the round section below for why.
#   4. a `PREVIOUS WORK` heading (any case, any `#` depth), and INSIDE that section:
#        CLAIM: WIP: BRANCH: WORKTREE: PRIOR:   — each with a non-empty value, and WIP's value
#        BEGINNING `issue-<N>` (`pr-<N>` for a fixer's PR key). See the fourth contract below.
#
# ── WHAT IS NORMALISED, AND WHAT IS STILL REFUSED (#4350, AX #10183) ────────────────────────────
# The gate knows the shape it wants, so it APPLIES it instead of refusing a legible brief that spells it
# differently. Measured: four dispatch attempts, four refusals, every one about the shape of a line.
#
#   NORMALISED (silent — pure re-spelling supplies no meaning): a label delimiter of `:`, `—`, `–`,
#   `->`, `=>`, `→`, ` - `, ` -- ` or `<TAB>:`; a bullet or ordered-list marker; paired `**`/`*`/`_`/
#   backtick wrapping around the label; wrapped continuation lines under a label (a continuation that
#   begins `#2866` is NOT a heading — CommonMark §4.2 needs 1-6 `#` then a space, tab or end of line);
#   and a label written anywhere in the brief that a section scope allows.
#   NORMALISED (ECHOED — the gate supplied or INFERRED meaning, and says so on stderr, non-blocking): a
#   `RUNG:` line that names the TOOL without the redundant digit (`web_search` with the model named IS
#   rung 2); a `WIP:` key found ANYWHERE in the value (`#4350`, `issue-4350`, `pr-4350`); a `WIP:` key
#   INFERRED from a PREVIOUS WORK block that names exactly ONE structured key.
#   REFUSED (behaviour, unchanged): a missing `RESEARCH FIRST` / `PREVIOUS WORK` block; no
#   `CONTRADICTION TEST`; a `RUNG:` naming no allowed tool (so `exa`-only stays refused, owner ruling
#   2026-10-31) or naming only a bare digit or `not taken`; a `WIP:` with ZERO or with TWO OR MORE
#   distinct keys (a guess would be the gate inventing meaning); a `WIP:` that claims ABSENCE for an
#   issue that `refs/wip/*` holds a snapshot for; a `pr-` key outside the fixer/reviewer roles; and the
#   `#3442` non-vacuity block for a reviewer.
#
# ⛔ ONE PASS, NOT ONE LAYER PER ATTEMPT (#4152). A brief with NO `PREVIOUS WORK` section is missing the
# block AND the key shape of the `WIP:` line that block must contain, and it is refused for BOTH in the
# same response (`PREVIOUS-WORK-SECTION` + `PREVIOUS-WORK-WIP`). Why that is not redundant: the four
# other labels are free-form and are enumerated by the block's own bullet, so the block's absence tells
# the author everything about them — but the KEY SHAPE is a rule the enumeration does not state, so an
# author who is told only "add the block" writes the natural honest `WIP: none — no branch on origin`
# and is refused a SECOND time for a rule nobody mentioned. MEASURED 2026-11-18: three dispatch
# attempts to start one lane, the third only after the refusal had been re-read twice.
#
# ⛔ AND `worker` IS AN ALIAS OF `lane`, FOLDED ONCE BEFORE ANY RULE SEES IT (#4152). The AUTHORED-brief
# path grades `worker` (`nonblocking-dispatch.sh`, `pr-doctor.py`) while an author's cheap pre-flight is
# `--check <file>`, whose role defaults to `lane` — and #4152 was measured on exactly that pair giving
# two different answers about one brief. Every rule in this file already treats the two identically;
# folding them (`brief_gate_grade_role`) means they CANNOT drift apart, instead of leaving two names
# for one contract and hoping. `--section worker` still renders (it is the role pr-doctor splices) and
# is byte-identical to `--section lane`, so the gate still cannot refuse its own advice.
#
# Two labelled fields are not decoration: they are the two halves of the pass that the two measured
# incidents each skipped, and the rung line is what stops "research" from degrading into "I thought
# about it" — rung 3 (`web_fetch`) is always available, so the field is never unsatisfiable.
#
# ── THE FOURTH CONTRACT: PREVIOUS WORK (#3484) ──────────────────────────────────────────────────
# Two mechanisms make a reaped claim safe, and BOTH were voluntary: `scripts/lane-wip.py` ("did the
# lane finish, or stop mid-WIP, and WHAT is the WIP?", invoked by nothing on the dispatch path) and
# `scripts/bg-rescue-wip.sh` (archives uncommitted work to `refs/wip/<slug>` on origin). Measured
# 2026-11-05: **222 rescued `refs/wip/*` archives existed and nothing told the next actor to look at
# them**, `claims.sh`/`claim-reaper.sh` mentioned WIP ZERO times, and the same session produced three
# branches for one issue, two for another, and a dispatch on an issue whose PR already existed. A
# released claim reads as *"nothing happened here"* when it should read as *"here is what someone
# already did"*.
#
# So the brief must carry the measurement, and — the half that is not prose — the gate REFUSES a
# `WIP:` line that names NO ref while `refs/wip/*` holds one that belongs to the issue the line is
# keyed to. `silence is not freedom`, the polarity `claim-unreadable` already uses for the claim
# registry. The check is a CONTRADICTION test, not a substance test: it cannot tell whether the
# author READ the ref, and the next actor still has to read it.
#
# ⚠️ STATED RESIDUAL — THE WIP CROSS-CHECK IS BEST-EFFORT, AND DELIBERATELY SO, IN THREE WAYS.
#   (a) COVERAGE: it bites on a brief whose `WIP:` line carries a REAL ISSUE number in its KEY. Scope, and
#       nothing broader: an `issue-` key that carries no digit inside its first bracket is the canonical
#       slot `issue-<N>` (a CLOSED bracket, which the canonical block ships) and is ADMITTED — the gate
#       cannot refuse its own advice, the same licence the research contract gives its own `<…>` slots.
#       A number OUTSIDE the bracket (`issue-<x> 4242`) leaves the key unparsable and is admitted as the
#       slot too; that adds no capability an author needs (the bare slot already admits), and it is named
#       so the limit can be re-measured rather than trusted. The direction is one-way, not a biconditional:
#       anything swallowed as the slot carries no digit in its first bracket, but not every digit-free
#       value is swallowed (`issue-slot4242`, with no bracket at all, is REFUSED as unkeyed).
#       ⓘ AND A `pr-<digits>` KEY IS NEVER RESOLVED AGAINST `refs/wip/*`: those refs are ISSUE-keyed, so a
#       `pr-` key is accepted for fixer/reviewer roles and its absence claim is unchecked (measured: a
#       fixer brief with `pr-<4242> -> none` and a matching `refs/wip/issue-4242-…` on origin is admitted
#       with no token). That is the same fact this file states later — `issue-<N>` is "the only one the
#       cross-check can resolve" — and it belongs in the limit, not only in the code.
#   (b) MEASUREMENT: it needs a repository and a reachable `origin`. With neither, the gate says so on
#       stderr (the word `UNVERIFIED`, naming the issue) and ADMITS the brief, because refusing
#       every dispatch on a moment's network failure converts a memory gap into a fleet-wide outage.
#       The claim pre-flight on this same dispatch path already hard-depends on that reachability, so
#       the ordinary case is the measured one.
#   (c) NAME, NOT CONTENT: it can prove that a snapshot EXISTS for an issue, never that the snapshot
#       contains the work you need. Reading it is the next actor's job — which is why the line says so.
# The refusal is deterministic and per-issue, so (a) and (b) are boundaries of a real check rather than
# a hopeful one; and `--wip-refs` (the verb `claim-reaper.sh` and `claims.sh` consume) fails CLOSED for
# the handover record, where abstaining costs nothing.

# ── THE SECOND CONTRACT, AND WHY IT LIVES IN THIS FILE (#3442) ───────────────────────────────────
# For role `reviewer` there is a THIRD requirement, on top of the two above:
#
#   3. a `MUTATION ATTRIBUTION` heading (any case, any `#` depth) — for role `reviewer` only —
#      carrying EITHER
#        `NO NEW ASSERTIONS: <why>`   the diff adds no assertion at all, or
#        a table whose header names `assertion`, `mutant` and `reddened`, plus at least one data
#        row with >=3 non-empty cells.
#
# WHY. Review had NO contract requiring that a new assertion CAN FAIL, so a PR could be reviewed
# clean three times on the strength of a guard whose test stays GREEN with the bug restored, and
# nothing on the path noticed. Measured in ONE night across five PRs (agent-infra#3442, and the
# instances are recorded in `docs/ops/review-non-vacuity-baseline.md`):
#   #3355  a liveness leg no `Mutation` ever produced — the CI shard never exercised it
#   #3368  `assert_absent "unbound variable"` stayed GREEN because the fixture set `CELL_HOME`
#   #3368  deleting the whole record-based probe left both gates green on a PREFIX match
#   #3374  a phrase `cell-install.sh` prints UNCONDITIONALLY was grepped from the whole log
#   #3355  `ceiling == 3` could not be reddened — the value is capped regardless
# #3368's own review named the root verbatim: "No mutation leg for the new gate — which is exactly
# how findings 1 and 2 survived three recorded clean reviews." The ABSENCE of the mutation leg is
# not a missing test; it is why the vacuous assertions went undetected.
#
# WHY HERE, AND NOT IN A NEW MODULE. `brief-gate.sh` is already the ONE place a dispatch contract is
# decided, is already presence-required in `check-single-source.sh`'s EXECUTED set, and is already
# installed on every box. A new `mutation-attribution.sh` that the gate SOURCED would put every
# dispatch on that box behind a file nothing installs — the `lane-env.sh` failure (#3060) exactly.
#
# WHY THE VERDICT SIDE READS THIS SAME PARSER. `record-review.sh` refuses to mint a FRESH `clean`
# verdict over a review artifact that carries no such block (`--mutation-missing` below is its
# input). That file is the ONLY place a comment becomes a clean claim, so gating it is what turns
# "the reviewer was told" into "the verdict cannot be minted without it" — the #2258 argument, one
# layer down: a rule that lives only in the brief is exactly as strong as the weakest reviewer.
#
# ⚠️ WHAT THIS BUYS, PRECISELY — the same limit the research contract states, and it must be stated
# or a green run will be read as more than it is. The check is PRESENCE AND SHAPE, never SUBSTANCE:
# it cannot tell a mutant that really reddens the named row from one the author invented, and it
# cannot tell an EQUIVALENT mutant from a killed one (undecidable in general — `cacm.acm.org/research/
# how-do-java-mutation-tools-differ/`, and the classic adoption blocker in the mutation-testing
# literature). What it removes is the measured failure mode: a clean verdict with NO attribution at
# all, which is indistinguishable from a guard nobody ever tried to break.
# ── THE ROUND, AND WHY A GATE NEEDS ONE (#3441) ───────────────────────────────────────────────
# Rounds 1-3 converge on "is this fix correct?" — a question local reading CAN answer. Past round 3
# the loop has stopped converging, and the recurring cause is that we are re-deriving a decision the
# field has already settled, or re-inventing a guard a comparable project has already hardened. So
# from round 4 the brief must carry a `COMPARABLES:` line naming what COMPARABLE / COMPETITOR
# implementations do for the mechanism under review. The round is supplied by the caller
# (`merge-one.sh` derives it from `REV_ROUND` / `state/reviewround-<PR>`), because a brief generator
# with no round input cannot tell round 1 from round 7 — which is the plumbing half of #3441.
#
# ⛔ WHY A LABEL AND NOT A WORD-SEARCH INSIDE `EXTERNAL:` (fresh review of #3441, P1). The first draft
# matched /comparable|competitor/ against the `EXTERNAL:` line — and the CANONICAL BLOCK THIS FILE
# EMITS already says "how comparable systems solve this", so the clause was satisfied by the gate's
# OWN BOILERPLATE for every generated brief at every round. It could not fire on the one path #3441
# exists for: it refused only a hand-written brief that happened to avoid those words — a gate whose
# PASS was supplied by itself. A separate label cannot be satisfied that way: the round>=4 block emits
# it with a placeholder, an earlier round's block does not emit it at all, and the validator requires
# a non-empty value. So the refusal now means something checkable — "this brief was not built for a
# round>=4 review" — which is exactly the missing-round-plumbing defect.
#
# ⚠️ THIS IS STILL A SHAPE CHECK, NOT A CONTENT CHECK. It requires the LABEL and a non-empty value; it
# cannot tell a real survey from a token mention. That is stated here for the same reason RUNG's tool
# vocabulary is: a green run is not evidence the research was good, and the contract's own section says
# so.
#
# ── FAIL-CLOSED, ALWAYS ──────────────────────────────────────────────────────────────────────────
# A missing brief, an unreadable brief, an EMPTY brief, an unknown role, or a validator that cannot
# run all REFUSE. There is no "skip the gate" flag, no environment variable that turns it off, and
# no role that is exempt: a gate a caller can opt out of by omission is not a gate (#1884).
#
# ── WHAT THIS FILE DELIBERATELY DOES NOT DO ─────────────────────────────────────────────────────
# It does not judge the CONTENT — it cannot tell a good research plan from a token one, and pretending
# otherwise would manufacture confidence. It enforces PRESENCE and SHAPE, which is the half a machine
# can actually decide; the orchestrator reviews the substance. Stated here so no reader takes a
# green run as "the research was done".
#
# Exit codes, because callers branch on them (they are NOT interchangeable):
#   0   the brief satisfies the contract
#   80  REFUSED — the brief is deficient, and nothing was started (BRIEF_GATE_REFUSED)
#       ⛔ 80, NOT 74: 74 is AGENT_LAND_BACKLOG (and pi's own EX_IOERR), and sharing it made a
#       land-backlog refusal read as a brief refusal — opposite remedies (#2258 review).
#   78  the gate CANNOT RUN (bad usage / unknown role) — a cannot-verify is never a pass
#
# Callers (one implementation, called from each): `spawn-gate.sh::run_agent` (which covers
# `lane.sh`, `fix-one.sh` and any future caller of the helper), `merge-one.sh`'s own `run_agent`,
# `nonblocking-dispatch.sh` (in the FOREGROUND, before it backgrounds the worker),
# `orch-send.sh`, `safe-send.sh`, and `pr-doctor.py` (which splices `--section` into the brief it
# writes). `brief-gate.test.sh` §E reads the DECLARED REGISTRY of those paths
# (`brief-gate-census.tsv`) and asserts every declared DISPATCHER still carries its gate call and every
# declared NEEDLE is still present — so a declared dispatch path cannot lose its gate silently.
# ⛔ BOUNDED CLAIM: a file that merely MENTIONS the gate reddens nothing (the membership EQUALITY that
# used to catch that was a content pin, deleted under #4336 Part A row 1), and declaring a new path in
# the registry is a choice, not something this suite infers. A new LAUNCH path that spawns `pi` is still
# caught — by `spawn-gate.test.sh`'s invoker-set equalities, not by this census.
set -u

BRIEF_GATE_REFUSED=80
BRIEF_GATE_UNAVAILABLE=78

# ⛔ THE FIELD SEPARATOR, HOISTED ONCE (#4350). The parser emits tab-separated records and the reader
# splits them with `${var%%"$_tab"*}`, NEVER with a multi-variable `IFS=$'\t' read -r a b c` — that
# truncates a value carrying an embedded TAB (`keyless<TAB>— why`) or a trailing CR, which are exactly
# the carriers the suite pins.
_tab="$(printf '\t')"

# The closed vocabulary a `RUNG:` value must name. Rung 1 = the perplexity MCP; rung 2 = the
# `web_search` tool (model stated explicitly, `sonar`); rung 3 = `web_fetch`. A rung digit
# alone is not a decision — the tool is what makes the plan executable, so both are required.
# ⛔ `exa` is deliberately ABSENT from this vocabulary: the server was uninstalled by owner
# ruling (2026-10-31, "external research should be perplexity"). Named here so the absence
# reads as a decision, not an omission.
# ⚠️ WHAT THAT BUYS, PRECISELY (a review measured the wider claim and it was false): a brief
# whose `RUNG:` line names ONLY `exa` is REFUSED, because no allowed tool is then present.
# The gate checks PRESENCE and SHAPE, never content — a brief naming `exa` ALONGSIDE an
# allowed tool still passes (`RUNG: 3 — web_fetch / exa` → exit 0), and that is correct: it
# also lets a brief mention `exa` solely to prohibit it (`RUNG: 3 — web_fetch (exa is
# uninstalled)`) pass, which a substring ban would wrongly refuse. So the vocabulary makes
# `exa` an unusable ROUTE, not a forbidden WORD. See "WHAT THIS FILE DELIBERATELY DOES NOT
# DO" above; the prohibition itself lives in the research skill and the owner's ruling.
BRIEF_GATE_TOOLS='perplexity, web_search, web_fetch, context7'

# The review round from which a review brief must carry a `COMPARABLES:` line (#3441).
# Owner ruling, 2026-11-04: past round 3 the question changes from "does this line work" to "what does
# the field do", so the mandate starts at 4.
BRIEF_GATE_COMPARABLE_ROUND=4

# brief_gate_round_norm <value> — a round is a positive integer or it is 0 (unknown).
# ⛔ NEVER default an unreadable round to 1 in a way that would let a round-7 brief claim round 1: every
# coercion treats anything non-numeric as UNKNOWN (0), so a caller that loses the round never has it
# silently upgraded by this function.
# ⛔ BUT `0` IS BELOW THE THRESHOLD, SO THE COMPARABLE MANDATE IS SKIPPED AT UNKNOWN — state that
# plainly, because it is a RESIDUAL, not a protection (round 4 review, P2). The earlier text here
# claimed the opposite — "UNKNOWN is checked for the comparable clause as well — a caller that loses
# the round does not thereby buy the round-3 contract" — and that is FALSE: the validator is
# `(gr_round + 0) >= (gr_cmp + 0)`, so 0 >= 4 is false and no `EXTERNAL-COMPARABLES` is demanded.
# Measured: `--missing <file> reviewer` and `--missing <file> reviewer banana` both print no such
# token. The sibling arm comment by NAME ("ROUND ≥ 4 REQUIRES THE COMPARABLE CLAUSE", in
# `BRIEF_GATE_AWK` below — cited by name, never by line: round 5 review, P3, an earlier cite of
# `:~215` was already stale when it was written) and `brief-gate.test.sh` pin the REAL behaviour. A
# false sentence is bad on its own, but
# this one asserts a fail-open protection for a gate — a lane reading it would think deleting the
# residual arms is safe, which is the missing-plumbing class #3441 exists to close. Reachability is
# what bounds it: `merge-one.sh` always supplies the round for a review, so UNKNOWN is not a state any
# harness review path reaches.
# ⛔ NINE DIGITS, THE `is_limit` BOUND, because `$(( 10#… ))` on a longer value WRAPS INTO A NEGATIVE
# number (fresh review of #3441, P2: 9223372036854775808 -> -9223372036854775808). A negative round is
# neither 0 nor >= the threshold, so it would slip past the mandate — the exact fail-open arithmetic
# class this tree's `is_limit` exists for. No harness path produces one today, and ⛔ THE BOUND IS NOT A
# PROTECTION FOR THE MANDATE (round-15 review, P3 — this sentence used to claim exactly that, twelve
# lines after the block above calls the same value a RESIDUAL): it coerces a malformed round
# DETERMINISTICALLY TO UNKNOWN (0), and `0 >= 4` is false, so the round-4 mandate is SKIPPED either way.
# What the bound buys is that the skip is a named, testable state (`(round-bound)` in
# `brief-gate.test.sh` asserts `rc=0`) instead of an arbitrary wrapped integer. Claiming otherwise
# would tell a lane the opposite of what the code does — the false-sentence class this file's own
# comments were corrected for twice.
brief_gate_round_norm() { # <value> -> integer (0 = unknown)
  case "${1:-}" in
    ''|*[!0-9]*) printf '0\n' ;;
    *)
      if [ "${#1}" -le 9 ]; then printf '%s\n' "$(( 10#${1} ))"; else printf '0\n'; fi ;;
  esac
}

# brief_gate_missing <brief-file|-> [role] [round] — print ONE token per missing element, nothing
# when complete. `-` reads stdin (pane orders are passed inline, not as files). An unreadable or empty
# brief prints NO-FILE / EMPTY rather than pretending the parse failed for some subtler reason.
#
# ⛔ THE PARSE IS ONE awk PASS ON PURPOSE. It is the same shape #2148's suite drives and it needs no
# python at dispatch time — a gate that adds an interpreter to every spawn is a gate that will
# eventually be "temporarily" worked around on the box that lacks one.
brief_gate_missing() { # brief_gate_missing <brief-file|-> [role] [round]
  local f="${1:--}" role="${2:-lane}" rnd body=""
  rnd="$(brief_gate_round_norm "${3:-0}")"
  if [ "$f" != "-" ] && { [ ! -e "$f" ] || [ ! -r "$f" ]; }; then
    printf 'NO-FILE\n'
    return 0
  fi
  # ⛔ THE BODY IS READ ONCE, HERE, AND RE-FED TO EVERY PASS — for stdin AND for a file. Two awks
  # reading `-` in sequence would leave the second one at EOF, and a role that needs both contracts
  # would then report the first as satisfied and the second as absent on the SAME input — a refusal
  # that depends on how many times the caller happened to pipe the brief. (The trailing newline is
  # restored because command substitution strips it, and awk drops a final line that carries none.)
  if [ "$f" = "-" ]; then body="$(cat)"; else body="$(cat "$f")"; fi
  if [ -z "$body" ]; then printf 'EMPTY\n'; return 0; fi
  printf '%s\n' "$body" | awk -v gr_mode=missing -v gr_role="$role" -v gr_round="$rnd" -v gr_cmp="$BRIEF_GATE_COMPARABLE_ROUND" "$BRIEF_GATE_PARSE_AWK"
  if [ "$role" = "reviewer" ]; then printf '%s\n' "$body" | awk "$BRIEF_GATE_MUTATION_AWK"; fi
}

# ── THE ONE PARSER: the research shape, the PREVIOUS WORK shape, AND the `WIP:` values the ───────
# ── cross-check reads — in a single pass, because two recognizers are two answers ────────────────
# ⛔ ONE PROGRAM, NOT TWO (#4350). Until this change the research/shape contract ran in
# `BRIEF_GATE_AWK` and the `WIP:` reader in `BRIEF_GATE_WIP_AWK`, each carrying its OWN copy of
# `_qskip`, `_fence`, the heading test and the label matcher. Two recognizers for one question are two
# answers waiting to differ, and they already had: `#3484` cycle 3 (`WIP-:`) and `#3621` cycles 2-3
# (`WIP_:`, `WIP<TAB>:`) were all FAIL-OPEN incidents whose entire mechanism was "the shape parser saw a
# `wip` label and the reader did not". Here the shape flag (`pwwip`) and the value list (`_wv`) are set
# in the SAME `_flush()` branch, so a parser split is impossible by construction, not by test.
#
# ⛔ AND IT NORMALISES INSTEAD OF REFUSING (owner ruling AX `#10183`; measured in `#4350`). Four
# dispatch attempts, four refusals, every one about the SHAPE of a line and none about the work:
# `INTERNAL — x` instead of `INTERNAL: x` (1-3), a `RUNG:` line carrying the tool but not the redundant
# digit (4), `WIP: none for #N` (5), and — the real one (6) — a wrapped continuation line beginning
# `#2866`, which the old test read as a MARKDOWN HEADING and which therefore silently closed the block.
# That last one is not an author error: CommonMark §4.2 says a heading is 1-6 `#` followed by a space,
# a tab or end of line, so `#2866 …` is not a heading at all. The test was simply wrong. Every label
# delimiter below (`:`, `—`, `–`, `->`, `=>`, `→`, ` - `, ` -- `, `<TAB>:`) is accepted and normalised.
#
# Output modes (`-v gr_mode=`):
#   all     — the missing tokens, `N\t` normalisation records, `W\t<keys>\t<value>` per `WIP:`,
#             `C\t<key>` per distinct structured key, and the `OK\t1` completion sentinel
#   missing — the missing tokens only (the cheap diagnostic verb)
#   wip     — the `W`/`C` records + `OK\t1` (the back-compat reader path)
# ⛔ THE `OK\t1` SENTINEL IS A FAIL-CLOSED GUARD (all mode). A caller that sees no sentinel and a
# non-zero exit refuses with 78 — a crashed parser must never read as "zero missing tokens".
# shellcheck disable=SC2016
BRIEF_GATE_PARSE_AWK='
# ⛔ QUOTED MATERIAL IS NOT A CLAIM — the rule the NON-VACUITY parser states, applied to BOTH carrier
# contracts as well (fresh-context review of #3484, P1). Without it a brief could satisfy the WHOLE
# PREVIOUS WORK block by pasting the canonical block inside a fence, and the cross-check would then read
# the QUOTED `issue-<N> -> refs/wip/<ref>` as the author’s own claim and switch itself off — a
# fail-open in the one machine check this change adds. Indentation is measured in COLUMNS (a TAB is the
# next 4-column stop), because four columns is an indented CODE BLOCK to every renderer.
# Returns the content of `s` after its leading whitespace, or a sentinel for an indented code block.
function _qskip(s,   col, ln, q, c, tw, ind) {
  col = 0; ind = 0; ln = length(s)
  for (q = 1; q <= ln; q++) {
    c = substr(s, q, 1)
    if (c == " ") { col++; ind++; continue }
    if (c == "\t") { tw = 4 - (col % 4); col += tw; ind += tw; continue }
    break
  }
  if (ind >= 4) return "\001"
  return substr(s, q)
}
# ⛔ A FENCE IS CLOSED ONLY BY ITS OWN CHARACTER, IN A RUN AT LEAST AS LONG, AND WITH NO INFO STRING —
# the three CommonMark rules the NON-VACUITY parser already had to learn twice. Sets `fence`.
# ⛔ AND THE CLOSER IS CRLF-SAFE (`rest ~ /^[ \t\r]*$/`): a `<CR>` left on the line on macOS made the
# closer carry an "info string" and the fence never closed, which swallowed the rest of the brief.
function _fence(s,   fc, fl, q, rest) {
  fc = substr(s, 3, 1)
  fl = 0
  for (q = 3; substr(s, q, 1) == fc; q++) fl++
  rest = substr(s, q)
  if (!fence) { fence = 1; fencec = fc; fencelen = fl }
  else if (fc == fencec && fl >= fencelen && rest ~ /^[ \t\r]*$/) fence = 0
  return 1
}
# ⛔ COMMONMARK §4.2 ATX HEADING DETECTION, INTERVAL-FREE (BSD awk, gawk AND mawk). `{1,6}` interval
# expressions are not portable to the oldest mawk this tree still meets (`check-portability-traps.sh`),
# so the run is matched greedily and its LENGTH is tested. `#2866 …`, `#4350` and `#######` all yield
# 0 — a column-0 issue reference is a CONTINUATION LINE, never a section boundary.
function _heading(s,   n, c) {
  if (!match(s, /^#+/)) return 0
  n = RLENGTH
  if (n > 6) return 0
  c = substr(s, n + 1, 1)
  if (c == "" || c == " " || c == "\t" || c == "\r") return n
  return 0
}
# ⛔ THE CLOSED LABEL VOCABULARY (#4350). `_label` used to accept `^[A-Za-z][A-Za-z0-9 _-]*:` — ANY
# capitalised word followed by a colon — which made a wrapped prose line (`See #2866 — fixed earlier`)
# and every unrecognised ALL-CAPS label look like part of the previous value. Matching ONLY the ten
# canonical stems is what lets a line be classified instead of guessed at.
# The wrapping forms are normal markdown: a bullet, an ordered marker, and PAIRED decoration
# (`**INTERNAL** —`, `` `EXTERNAL` -> ``, `- **WIP:** x`). ⛔ A CLOSING decoration is only undressed
# when a LEADING one was present, which is what keeps `WIP_:` REFUSED: `_` is not a delimiter and not a
# wrapper, so that line matches no label at all and the brief is refused for having no `WIP:` line
# (the `(H58*)` arms). Delimiters are matched in a strict order — COLON FORMS BEFORE the spaced
# hyphen — so the legacy spellings `WIP-:`, `WIP --:` and `WIP- :` land in the colon arm.
# Sets: `_lab` (canonical lowercase stem, or ""), `_rest` (the value after the delimiter), `_lnorm`
# ("" for the canonical colon, else the `delim-*` rule name recorded for telemetry).
function _label(s,   t, tl, had, r2, pre) {
  _lab = ""; _rest = ""; _lnorm = ""
  t = s
  sub(/^[ \t]+/, "", t)
  while (1) {
    if (t ~ /^[-*+][ \t]+/) { sub(/^[-*+][ \t]+/, "", t); sub(/^[ \t]+/, "", t); continue }
    if (t ~ /^[0-9]+[.)][ \t]+/) { sub(/^[0-9]+[.)][ \t]+/, "", t); sub(/^[ \t]+/, "", t); continue }
    break
  }
  had = 0
  if (t ~ /^[*_`]/) { had = 1; sub(/^[*_`]+/, "", t); sub(/^[ \t]+/, "", t) }
  tl = tolower(t)
  if (!match(tl, /^(internal|external|rung|comparables|contradiction[ \t-]+test|claim|wip|branch|worktree|prior)/)) return ""
  _lab = tolower(substr(tl, 1, RLENGTH))
  gsub(/[ \t-]+/, " ", _lab); sub(/[ \t]+$/, "", _lab)
  r2 = substr(t, RLENGTH + 1)
  if (had) sub(/^[*_`]*/, "", r2)
  if (r2 ~ /^[ \t-]*:/) {
    pre = r2; sub(/:.*$/, "", pre)
    if (pre ~ /\t/) _lnorm = "delim-tab-colon"
    sub(/^[ \t-]*:/, "", r2)
  }
  else if (r2 ~ /^[ \t]*—/) { _lnorm = "delim-emdash";   sub(/^[ \t]*—/, "", r2) }
  else if (r2 ~ /^[ \t]*–/) { _lnorm = "delim-endash";   sub(/^[ \t]*–/, "", r2) }
  else if (r2 ~ /^[ \t]*->/) { _lnorm = "delim-arrow";    sub(/^[ \t]*->/, "", r2) }
  else if (r2 ~ /^[ \t]*=>/) { _lnorm = "delim-fatarrow"; sub(/^[ \t]*=>/, "", r2) }
  else if (r2 ~ /^[ \t]*→/) { _lnorm = "delim-uarrow";   sub(/^[ \t]*→/, "", r2) }
  else if (r2 ~ /^[ \t]+--?([ \t]|$)/) { _lnorm = "delim-dash"; sub(/^[ \t]+--?/, "", r2) }
  else { _lab = ""; return "" }
  _rest = r2
  sub(/^[ \t]+/, "", _rest); sub(/[ \t]+$/, "", _rest)
  gsub(/^[*_`]+/, "", _rest); gsub(/[*_`]+$/, "", _rest)
  sub(/^[ \t]+/, "", _rest); sub(/[ \t]+$/, "", _rest)
  return _lab
}
# ── NORMALISATION RECORDS (AX #10183 §1: pure re-spelling is SILENT, supplied/inferred meaning is
# ECHOED). One record per rule, deduped, printed as it is decided.
function _note(kind, rule, msg) {
  if (kind == "silent") { if (!_nsn[rule]++) printf "N\tsilent\t%s\n", rule }
  else { if (!_nen[rule]++) printf "N\techo\t%s\t%s\n", rule, msg }
}
# ⛔ ONE NEGATION TEST, CALLED BY EVERY ARM THAT INFERS A RUNG (drainer review, 2026-12-13). The `ht`
# arm below scanned each mention for a cue in a clause-clipped 16-character window, while the `sonar`
# arm had NO guard at all — so `RUNG: exa only — sonar is not installed` was ADMITTED and echoed as
# `rung 2 (web_search model="sonar")`, defeating the owner ruling (2026-10-31) that an `exa`-only line
# stays REFUSED, and asserting a rung the author had explicitly said was unavailable. Two recognizers
# for one question is the exact fail-open class this file’s single-parser rewrite exists to remove, so
# the test lives here ONCE and both arms call it. Sets `_mt_abs` (the absolute offset of the leftmost
# NON-negated mention) and returns 1 when one exists. Returns 0 when every mention is negated — and
# then the caller infers NOTHING, because a guess would be the gate inventing meaning (the same reason
# a zero/2+-key `WIP:` is refused rather than guessed).
function _open_mention(vl, re,   _rest, _off, _abs, _pre, _post, _np, _nq, _pp, _qq, _adv) {
  _mt_abs = 0
  _rest = vl; _off = 0
  while (match(_rest, re)) {
    _abs = _off + RSTART
    # pre-gap: the text before this mention, keeping only what follows the last clause separator
    _pre = tolower(substr(_rest, 1, RSTART - 1))
    _np = split(_pre, _pp, /[][();,.|—–-]/)
    if (_np > 1) _pre = _pp[_np]
    _pre = substr(_pre, length(_pre) - 15)
    # post-gap: the text after it, keeping only what precedes the next clause separator
    # ⛔ DO NOT "FIX" THIS WINDOW TO INCLUDE THE SEPARATOR (drainer review cycle 3, P0 — measured). The
    # mention regex ends `([^a-z0-9_-]|$)`, so the character it consumes can itself be a separator. A
    # version that started the window one character earlier (`... RSTART + RLENGTH - 1`) to stop a
    # neighbouring-clause negation leaking in was WORSE in the fail-open direction: `_qq[1]` is then
    # always empty for a separator-leading window, so EVERY post cue after `;, . | — – )` became
    # invisible and `RUNG: sonar; not available`, `sonar, not available` and `web_fetch, unavailable`
    # were all ADMITTED while the parent and main refuse them at 80. No purely lexical rule can tell
    # "this cue belongs to the neighbouring tool" (`sonar; I did not use exa`) from "this cue belongs to
    # this tool" (`sonar; not available`) — the discriminator needs to know whether the next clause NAMES
    # another tool, which is a separate change. Until then the window stays here, which OVER-BLOCKS a
    # rare spelling (fail-closed, category B) instead of ADMITTING a negated tool (fail-open, category
    # A). Stated residual: the cue-belongs-to-a-neighbouring-tool case.
    _post = tolower(substr(_rest, RSTART + RLENGTH, 16))
    _nq = split(_post, _qq, /[][();,.|—–-]/)
    _post = _qq[1]
    # ⛔ "instead" IS A PRE-CUE ONLY. In "web_fetch instead of web_search" the word negates the tool
    # that FOLLOWS it, so reading it as a post-cue marked web_fetch — the rung the author actually
    # took — as negated and refused the brief (measured). Every other cue means the same thing
    # whichever side it sits on ("not taken — web_search", "web_search unavailable").
    # ⛔ `cannot` AND `unable` ARE CUES, AND THE `(^|[^a-z])` ANCHOR ALONE CANNOT SEE THEM (fresh-context
    # review, P1 — measured). The anchor is right for `not`/`no` (it keeps `cannot` from being read as
    # `not`, and `piano` from being read as `no`), but the two most natural ways to say a tool is
    # unavailable END in — or consist of — words a cue list that lacks them cannot see: WITHOUT them,
    # `RUNG: cannot use web_search` was ADMITTED and echoed as `rung 2 (web_search)`, and
    # `RUNG: cannot reach web_search, web_fetch only` selected the NEGATED tool over the one the
    # author took — the “never a rung” principle this block exists for, one word over. Listed on
    # BOTH sides: “cannot use web_search” is a pre-cue, “web_search cannot be used” a post-cue.
    if (_pre !~ /(^|[^a-z])(not|no|cannot|unable|unavailable|without|refus|fail|instead|nor)([^a-z]|$)/ \
        && _post !~ /(^|[^a-z])(not|no|cannot|unable|unavailable|without|refus|fail|nor)([^a-z]|$)/) {
      _mt_abs = _abs
      return 1
    }
    _adv = RSTART + RLENGTH; _off += _adv - 1; _rest = substr(_rest, _adv)
  }
  return 0
}
# ── THE RUNG CONTRACT (#2258), with AX #10183 Rule 1 self-healing ────────────────────────────────
# Rung 3 (`web_fetch`) is always available, so the field is never unsatisfiable, and the closed tool
# vocabulary stays exactly `BRIEF_GATE_TOOLS` — `exa` is DELIBERATELY absent (owner ruling, 2026-10-31).
# ⛔ MUTUALLY EXCLUSIVE `if / else if`: a canonical `RUNG: 2 — web_search model="sonar"` already names
# the digit AND the tool, so it must record nothing at all. An inferred rung is suppliable meaning and
# is ECHOED; a bare digit, an `exa`-only line, a `not taken` line and a substring spoof
# (`my-sonar-wrapper`) all stay REFUSED. The `-` inside the negated sonar class is load-bearing: it is
# what excludes `my-sonar-wrapper`.
function _rung_eval(v,   vl, hd, ht, hs, msg) {
  vl = tolower(v)
  hd = (v ~ /(^|[^0-9])[1-3]([^0-9]|$)/)
  ht = (vl ~ /(^|[^a-z0-9_-])(perplexity|web_search|web[ _-]?fetch|context7)([^a-z0-9_-]|$)/)
  hs = (vl ~ /(^|[^a-z0-9_-])sonar([^a-z0-9_-]|$)/)
  # ⛔ A COMPLETE DECLARATION WINS, AND IS SILENT — this arm runs FIRST so the negation guard below can
  # never refuse it (fresh-context review CYCLE 2, P2 — measured twice). `RUNG: 2 — web_search
  # model="sonar"; not used: exa` was REFUSED, contradicting this file’s own licence that a brief may
  # mention `exa` solely to PROHIBIT it; and `RUNG: 3 — web_fetch (rung 2 not used: web_search would not
  # load)` was refused too — that is the sentence the canonical block itself instructs an author to
  # write. Digit + allowed tool is a decision the author already made; nothing later may take it away.
  if (hd && ht) { rung = 1; return }
  # ⛔ AN EXPLICIT NEGATION IS NEVER A RUNG (review cycle 1, P3). `RUNG: not taken — web_search would not
  # load` was ADMITTED and ECHOED as `normalised RUNG -> rung 2 (web_search)` — the gate asserting the
  # opposite of the author’s statement. ⛔ IT MUST LEAD THE VALUE, not merely appear in it: `none of the
  # sources was authoritative` is an ordinary quantifier, and a negation in the middle of a sentence is
  # prose, not a declaration. The `exa is uninstalled` spelling is not in this vocabulary at all (it
  # states a different fact about a DIFFERENT tool, and it is a legal aside — see the licence above).
  # ⛔ ANY LEADING DECORATION, NOT JUST MARKDOWN WRAPPERS (review cycle 3, P3 — measured): `(not taken)`,
  # `— not taken`, `"not taken"`, `[not taken]`, `~~not taken~~` and `not_taken` all slipped past a
  # `^[ \t*_`]*` anchor and fell through to the tool-inference arm — which then ECHOED the rung the
  # author had explicitly said they did not take. The anchor is "the value LEADS with a negation", so it
  # is expressed as: only non-alphanumerics first, then the negation. That keeps a mid-sentence
  # quantifier out (`2 — web_search …; none of the sources` is decided by the complete arm above) while
  # making the decoration irrelevant. `_` and `-` are separators, so `not_taken` is caught too.
  if (vl ~ /^[^a-z0-9]*(not[ \t_-]+taken|not[ \t_-]+used|not[ \t_-]+consulted|none|n\/a)([^a-z0-9_-]|$)/) return
  if (!hd && ht) {
    # ⛔ THE EARLIEST NON-NEGATED MENTION, NOT A FIXED TOOL ORDER (fresh-context review, P2). The
    # previous perplexity→web_search→web_fetch ladder echoed `rung 2 (web_search)` for BOTH
    # `web_fetch (web_search would not load)` and `web_search unavailable, used web_fetch` — the gate
    # asserting the rung the author had just said they did NOT take, which is the same class of
    # falsehood the leading-negation guard above exists to stop, one clause over. A mention counts as
    # negated when a negation cue sits within ~16 characters EITHER SIDE of it (`… would not load` is
    # a post-cue, `not taken — web_search` a pre-cue), and the winner is the leftmost surviving one.
    # If every mention is negated nothing is inferred: rung stays 0, because a guess here would be the
    # gate inventing meaning — the same reason a zero/2+-key `WIP:` is refused rather than guessed.
    # ⛔ THE NEGATION WINDOW IS CLIPPED AT A CLAUSE BOUNDARY, AND THAT IS THE WHOLE RULE (fresh-context
    # review, cycle 2, P2 — measured). A cue does not reach across a paren, a semicolon, a comma, a
    # full stop, a pipe or a dash. Without the clip the window attributed a NEIGHBOURING clause negation
    # negation to the nearest tool and then, with every mention negated, refused the brief outright —
    # measured as four FALSE REFUSALS: web_fetch only, no other tool available / web_fetch instead of
    # web_search / web_fetch, no API key for web_search / web_fetch, no API key for web_search in
    # parens. A false refusal is exactly the disease this gate exists to cure (#4350), so the clip is
    # not a refinement: the window may only read the CLAUSE the tool sits in. "instead of" deliberately
    # survives the clip because it is not a separator — that is what keeps "web_fetch instead of
    # web_search" resolving to web_fetch while web_search, whose pre-gap reads " instead of ", stays
    # negated.
    _best = 0; _seli = 0
    _n = split("perplexity|web_search|web[ _-]?fetch|context7", _tools, "|")
    for (_i = 1; _i <= _n; _i++) {
      _re = "(^|[^a-z0-9_-])" _tools[_i] "([^a-z0-9_-]|$)"
      if (_open_mention(vl, _re)) {
        if (_best == 0 || _mt_abs < _best) { _best = _mt_abs; _seli = _i }
      }
    }
    # ⛔ SWITCH ON THE INDEX, NEVER ON `_tools[_i]` ITSELF — that entry is a REGEX SOURCE
    # (`web[ _-]?fetch`), so matching it against a tool-name regex silently fails and the value falls
    # through to context7. Measured while fixing this: `RUNG: web_fetch` echoed `context7`.
    if (_best == 0) return
    if (_seli == 1) msg = "rung 1 (perplexity)"
    else if (_seli == 2) msg = "rung 2 (web_search)"
    else if (_seli == 3) msg = "rung 3 (web_fetch)"
    else msg = "context7 (external docs)"
    rung = 1
    _note("echo", "rung-inferred", "brief-gate: normalised RUNG -> " msg)
    return
  }
  if (!ht && hs) {
    # ⛔ THE SAME NEGATION TEST THE TOOL ARM USES (drainer review, 2026-12-13 — measured). With no
    # guard here, `RUNG: exa only — sonar is not installed`, `RUNG: sonar not available` and
    # `RUNG: nothing worked; sonar not used` were all ADMITTED (main refuses all three at 80) and
    # echoed as `rung 2 (web_search model="sonar")`: the gate inferring the one tool the author had
    # just said they did not have, and defeating the owner ruling that an `exa`-only line is REFUSED.
    # A sonar mention is a rung only when it is NOT negated in its own clause.
    if (_open_mention(vl, "(^|[^a-z0-9_-])sonar([^a-z0-9_-]|$)")) {
      rung = 1
      _note("echo", "rung-inferred", "brief-gate: normalised RUNG -> rung 2 (web_search model=\"sonar\")")
    }
    return
  }
  # everything else (a bare digit, `exa`, a negation, a substring spoof, empty) leaves rung = 0
  #
  # ⚠️ STATED RESIDUAL — A DIGIT OUTSIDE 1-3 ALONGSIDE A VALID TOOL IS ADMITTED, AND THE ECHO NAMES WHAT
  # THE GATE USED. `RUNG: 4 — web_search model="sonar"` resolves to rung 2 with the echo
  # `normalised RUNG -> rung 2 (web_search)`. It is a residual rather than a rule because the value is
  # PROSE: `RUNG: 3 — web_fetch, see RFC 9110 section 4.2` contains the standalone tokens `4` and `2`,
  # so refusing every out-of-range digit would FALSE-BLOCK the most careful possible line. The author is
  # told which rung the gate took, which is the AX #10183 §1 requirement for supplied meaning; what this
  # cannot do is tell a declared rung from a numeral in a citation. Named so a later reader does not
  # read it as a protection.
}
# ── ONE KEY EXTRACTOR, SHARED BY EVERY CARRIER (#4350) ───────────────────────────────────────────
# The old split had the shape parser accept a `WIP:` line that the bash reader then had to re-derive
# keys for with a DIFFERENT set of regexes — the RFC 9413 parser-split fail-open class. Here every
# carrier’s keys come from this one function, and bash performs ZERO duplicate scanning.
#
# ⛔ PARENTHETICAL CITATIONS ARE STRIPPED FIRST, FOR EVERY KIND. `WIP: none (saw refs/wip/issue-9999,
# none here)`, `WIP: none (checked per issue #2866 (see comment))` and `CLAIM: unclaimed (stale
# refs/claims/issue-2866 reaped)` are CITATIONS, not claims — without this they hijack the work key
# and the cross-check measures an issue the brief is not about. Stripping is iterative so NESTED
# parentheticals go too; a live, outside-parenthesis `refs/wip/<slug>` is untouched.
#
# ⛔ TWO PORTABILITY RULES, BOTH LOAD-BEARING:
#   1. a match never CONSUMES a right-boundary character into `RLENGTH` (POSIX `match()` erases it
#      otherwise), so the character AFTER the span is tested explicitly — `fix/4242a`, `#1234abcd` and
#      `pr-4242x` are rejected while `issue-4242#9999` still keys 4242 (`#` is not `[a-z0-9]`);
#   2. every matched span is blanked UNCONDITIONALLY, even when the boundary test rejects it, so
#      `while (match(...))` is mathematically guaranteed to terminate.
# Bracket expressions put `]` FIRST (`[*?[]`), and the trailing-punctuation strip is a character walk
# rather than one ERE character class — an octal-escaped apostrophe inside a single-quoted bash string
# is a portability trap this tree already has a checker for, and a walk says the same thing plainly.
function _kblank(rs, rl) { _ks = substr(_ks, 1, rs - 1) sprintf("%" rl "s", "") substr(_ks, rs + rl) }
# ⛔ THE PATTERN IS A STRING, NOT A REGEX LITERAL, AND THAT IS A PORTABILITY REQUIREMENT, NOT A STYLE
# CHOICE. In POSIX awk a `/re/` used as a FUNCTION ARGUMENT is not a first-class value — it evaluates to
# the result of matching `$0` against it, i.e. 0 or 1 — so `_knum(/re/, "issue-")` silently matched
# NOTHING on mawk 1.3.4 while a literal-in-place `match()` worked. Measured on the target box: every
# `WIP:` key extraction returned an empty key list, which turned every embedded/inferred key into
# "unkeyed" and refused `WIP: none for #4350`. Dynamic regexes are the portable form.
function _knum(re, prefix,   m, rs, rl, ch, num) {
  while (match(_ks, re)) {
    rs = RSTART; rl = RLENGTH
    m = substr(_ks, rs, rl)
    ch = substr(_ks, rs + rl, 1)
    num = m; sub(/^.*[^0-9]/, "", num)
    _kblank(rs, rl)
    if (ch == "" || ch !~ /[a-z0-9]/) _kmap[prefix num] = 1
  }
}
# `refs/wip/<slug>` belongs to issue N iff N is a HYPHEN-DELIMITED SEGMENT of <slug> — VERBATIM the rule
# `brief_gate_wip_refs` publishes and the `match_rule` in `mcp-servers/orchestrator/server.py` implements
# (`fix-3442` -> yes, `fix-4242a` -> no, `fix/4242` -> no). ⛔ A SLASH IS NOT A SEPARATOR HERE: this
# function used `/[-/]/` while the bash matcher used `-` alone, which is the two-recognizers-two-answers
# drift this whole change removes — measured: a repo whose only snapshot was `refs/wip/fix/4242` had the
# key extracted here and no ref found there, so the handover check silently measured nothing. Aligned to
# the PUBLISHED rule, which is the one the reaper and `claims.sh` consume. At most ONE key per
# slug: `break` after the FIRST purely numeric segment, so `refs/wip/issue-4350-phase-2` and the
# legacy `refs/wip/fix-4242-attempt-2` do not manufacture a second key from `-2`.
function _krefwip(   slug, seg, n, i, c) {
  while (match(_ks, /refs\/wip\/[^ \t\r\n]+/)) {
    slug = substr(_ks, RSTART + 9, RLENGTH - 9)
    _kblank(RSTART, RLENGTH)
    if (slug ~ /[*?[]/) continue            # a GLOB is not a ref
    while (length(slug) > 0) {
      c = substr(slug, length(slug), 1)
      if (c == "." || c == "," || c == ";" || c == ":" || c == ")" || c == "\047" || c == "\"") slug = substr(slug, 1, length(slug) - 1)
      else break
    }
    if (slug == "") continue
    # ⛔ HYPHEN ONLY — the published rule, verbatim (`brief_gate_wip_refs` below and `match_rule` in
    # `mcp-servers/orchestrator/server.py`: `slug.split("-")`). ⛔ THIS LINE SHIPPED AS `/[-/]/` ONCE
    # WHILE THE COMMENT ABOVE IT CLAIMED THE ALIGNMENT — measured by review cycle 3 on a repo holding
    # only `refs/wip/fix/7777`: `--wip-refs 7777` said "no snapshot", while this function manufactured
    # `issue-7777` from the same slug, so the shape accepted a key the published rule does not own and
    # the cross-check was switched off by a ref that belongs to NO issue. One file may not give one
    # slug two answers.
    n = split(slug, seg, "-")
    for (i = 1; i <= n; i++) if (seg[i] ~ /^[0-9]+$/) { _kmap["issue-" seg[i]] = 1; break }
  }
}
function _extract_keys(v, kind,   k) {
  for (k in _kmap) delete _kmap[k]
  _ks = tolower(v)
  while (gsub(/\([^()]*\)/, " ", _ks) > 0) { }
  _knum("refs/claims/pr-[0-9]+", "pr-")
  _knum("refs/claims/issue-[0-9]+", "issue-")
  _krefwip()
  _knum("(^|[^a-z0-9_-])pr[ \t/_-]*#?[0-9]+", "pr-")
  _knum("(^|[^a-z0-9_-])issue[ \t_-]*#?[0-9]+", "issue-")
  # ⛔ STRUCTURED BRANCH PREFIXES, AND NO SLOT PREFIXES (`lane-`, `wt-`, `tm-`). A fleet worktree such
  # as `/home/cmux/tortoise/.worktrees/lane-3` or `/tmp/wt-1` carries a SLOT NUMBER, not an issue
  # number; resolving it as a key would make the cross-check measure an unrelated issue and could
  # refuse an honest brief. The left boundary is a token/path-segment start, so `fix/4242-fix-2` keys
  # 4242 once and never `fix-2`.
  if (kind == "branch") _knum("(^|[ \t/])(fix|feat|rescue|chore|docs|refactor|ci|test|bug|hotfix|issue)[/-][0-9]+", "issue-")
  # ⛔ A BARE `#<N>` IS A KEY IN A `WIP:` VALUE AND NOWHERE ELSE: `WIP: none for #4350` is the natural
  # spelling of the fact the contract exists for, while a bare `#<N>` in `CLAIM:`/`BRANCH:` is nearly
  # always a CITATION. Placeholder `<N>` never matches (`#` is required).
  if (kind == "wip") _knum("(^|[^a-z0-9_-])#[0-9]+", "issue-")
}
function _keylist(map,   k, n, i, j, t, out) {
  n = 0
  for (k in map) { n++; _kl[n] = k }
  for (i = 2; i <= n; i++) { t = _kl[i]; j = i - 1; while (j >= 1 && _kl[j] > t) { _kl[j + 1] = _kl[j]; j-- } _kl[j + 1] = t }
  out = ""
  for (i = 1; i <= n; i++) out = out (i > 1 ? "," : "") _kl[i]
  return out
}
# ── THE VALUE READER, ONE HOME ──────────────────────────────────────────────────────────────────
# Outer whitespace, then a trailing CR, then decoration, then whitespace again — the order matters:
# stripping decoration BEFORE the CR leaves `**value**\r` with a trailing `\r` that is not `[*_`]`,
# so the closing wrapper survives as the value. ⛔ THE ONE CARVE-OUT IS THE `keyless` CR CARRIER
# (`(H51d)`): the parity row’s whole point is that `keyless<CR>` — a separator followed by
# WHITESPACE ONLY — is still refused, and the CR has to reach the classifier for that to be testable.
# A CR-only value (`INTERNAL:\r`) therefore normalises to EMPTY and never satisfies a field.
function _undress(v,   t) {
  t = v
  sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
  if (t !~ /^keyless[\r\v\f]+[ \t]*$/) {
    sub(/\r+$/, "", t)
    sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
    gsub(/^[*_`]+/, "", t); gsub(/[*_`]+$/, "", t)
  }
  sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
  return t
}
# ── THE SINGLE FLUSH: shape flag AND value list in the SAME branch (the #3484/#3621 structural fix) ─
function _flush(   v) {
  if (cur_lab == "") return
  v = _undress(cur_val)
  # CONTRADICTION TEST is the ONE label allowed ANYWHERE (the schema says so, and the canonical block
  # puts it INSIDE `## RESEARCH FIRST`) — so it is READ BEFORE the section branches, not inside one.
  if (cur_lab == "contradiction test" && length(v) > 0) ct = 1
  if (cur_sec == "res") {
    if (cur_lab == "internal" && length(v) > 0) internal = 1
    if (cur_lab == "external" && length(v) > 0) external = 1
    if (cur_lab == "comparables" && length(v) > 0) cmp = 1
    if (cur_lab == "rung" && length(v) > 0) _rung_eval(v)
  } else if (cur_sec == "pw") {
    if (cur_lab == "claim" && length(v) > 0) { pwcla = 1; _extract_keys(v, "ctx"); for (_k in _kmap) ctx[_k] = 1 }
    if (cur_lab == "branch" && length(v) > 0) { pwbr = 1; _extract_keys(v, "branch"); for (_k in _kmap) ctx[_k] = 1 }
    if (cur_lab == "worktree" && length(v) > 0) { pwwt = 1; _extract_keys(v, "branch"); for (_k in _kmap) ctx[_k] = 1 }
    if (cur_lab == "prior" && length(v) > 0) pwpri = 1
    if (cur_lab == "wip") {
      # ⛔ PRESENCE ONLY, HERE — and the value is captured even when EMPTY, because the bash reader has
      # to see the bare `WIP:` label to refuse it (`(H26)`), while the SHAPE flag needs a real value.
      if (length(v) > 0) pwwip = 1
    # ⛔ THE CROSS-CHECK MUST SEE THE *UNDRESSED* VALUE, NOT THE RAW LINE (fresh-context review of this
    # PR, P2 — measured). The keys below are extracted from `v`, but the first version emitted
    # `cur_val`, so a wrapper closing on a CONTINUATION line survived into the claim:
    #   `WIP: **issue-4242 ->` + `refs/wip/issue-4242-phase-2**`
    # made the claim token `refs/wip/issue-4242-phase-2**`, which is a GLOB to the ref matcher — so an
    # honest brief that NAMED its snapshot was refused for contradicting that very snapshot (a false
    # block, and the direction that costs an author a round trip). `v` is the same string the keys came
    # from, so shape and cross-check now read one value; the `keyless<CR>` carrier survives because
    # `_undress` preserves it (`(H51d)`).
    _wv[++_wn] = v
      _extract_keys(v, "wip")
      _wkeys[_wn] = _keylist(_kmap)
    }
  }
  cur_lab = ""; cur_val = ""; cur_wrapped = 0
}
BEGIN { ins = 0; depth = 0; sec = 0; internal = 0; external = 0; rung = 0; ct = 0; cmp = 0
        pins = 0; pdepth = 0; pwsec = 0; pwcla = 0; pwwip = 0; pwbr = 0; pwwt = 0; pwpri = 0
        fence = 0; fencec = ""; fencelen = 0
        cur_lab = ""; cur_val = ""; cur_sec = ""; cur_wrapped = 0; _wn = 0 }
{
  line = _qskip($0)
  # 4+ columns of indent is an indented CODE BLOCK (CommonMark) — it ends any active value and is never
  # a label, a heading or a continuation.
  if (line == "\001") { _flush(); next }
  if (match(line, /^(```|~~~)/)) { _flush(); _fence(line); next }
  if (fence) next
  nh = _heading(line)
  if (nh > 0) {
    _flush()
    lc = tolower(line)
    # A heading at or above a section’s own depth closes it (subsections stay inside it). The two
    # sections are closed INDEPENDENTLY so neither can lend the other its labels.
    if (ins && nh <= depth) ins = 0
    if (pins && nh <= pdepth) pins = 0
    if (!ins && lc ~ /^#+[ \t]+research[ \t-]+first/) { ins = 1; depth = nh; sec = 1; next }
    if (!pins && lc ~ /^#+[ \t]+previous[ \t-]+work/) { pins = 1; pdepth = nh; pwsec = 1; next }
    next
  }
  # ── STRUCTURAL STOPPERS: each one ENDS the current label’s value rather than being appended to it.
  # A blank line, a thematic break (`---`, `***`, `___`), a table row, a blockquote, and an
  # unrecognised ALL-CAPS label (`NOTE:`, `STATUS:`, `TODO:`) are all "this is a different thought".
  if (line ~ /^[ \t\r]*$/) { _flush(); next }
  if (line ~ /^[ \t]*(-[ \t]*-[ \t]*-[- \t]*|\*[ \t]*\*[ \t]*\*[* \t]*|_[ \t]*_[ \t]*_[_ \t]*)\r?$/) { _flush(); next }
  if (line ~ /^[ \t]*\|/ || line ~ /^[ \t]*>/) { _flush(); next }
  _label(line)
  if (_lab != "") {
    _flush()
    cur_lab = _lab; cur_val = _rest; cur_wrapped = 0
    cur_blank = (length(_undress(_rest)) == 0 ? 1 : 0)
    cur_sec = pins ? "pw" : (ins ? "res" : "top")
    if (_lnorm != "") _note("silent", _lnorm)
    next
  }
  if (line ~ /^([-*+][ \t]+)?[*_`]*[A-Z][A-Z0-9 _-]+[*_`]*:([ \t]|\r?$)/) { _flush(); next }
  # ── CONTINUATION: any other line at <4 columns belongs to the ACTIVE label (this is the `#2866` case
  # and the whole point of the accumulator) — UNLESS the label carried NO value of its own, because the
  # presence contract is that a required field BEGINS ON ITS LABEL LINE (drainer review, 2026-12-13 —
  # measured). Without the `cur_blank` guard a blank label swallowed the next line whatever it was, so
  # `EXTERNAL:` left empty followed by `ToDo: I will look this up later` harvested that line as the
  # value and was ADMITTED (0) where main refuses 80; the byte-identical brief with `TODO:` was refused
  # here too, so the verdict turned on the CAPITALISATION of an unrelated word, and a decorated
  # `- ToDo:` spelling split the same case a third way. Guarding the VALUE (not the shape of the next
  # line) makes all three spellings one rule, keeps a wrapped value untouched, and stops an indented
  # continuation from being silently dropped by a label-shaped first line.
  # A trailing CR is stripped so a CRLF brief does not carry `\r` into the middle of a joined value; a
  # single-line `keyless` carrier has already been read by then, and `_undress` preserves its CR.
  if (cur_lab != "") {
    if (cur_blank) next
    cont = line
    sub(/\r$/, "", cont)
    if (line ~ /^#/) _note("silent", "non-heading-hash")
    if (cur_wrapped == 0) { _note("silent", "wrap-cont"); cur_wrapped = 1 }
    cur_val = cur_val " " cont
    next
  }
}
END {
  _flush()
  if (NR == 0) { print "EMPTY"; if (gr_mode == "all") print "OK\t1"; exit }
  if (gr_mode == "wip") {
    for (_j = 1; _j <= _wn; _j++) printf "W\t%s\t%s\n", _wkeys[_j], _wv[_j]
    for (_k in ctx) printf "C\t%s\n", _k
    print "OK\t1"
    exit
  }
  if (!sec) print "RESEARCH-SECTION"
  else {
    if (!internal) print "INTERNAL"
    if (!external) print "EXTERNAL"
    if (!rung)     print "RUNG"
  }
  if (!ct) print "CONTRADICTION-TEST"
  # ⛔ ROUND >= 4 REQUIRES THE COMPARABLE CLAUSE, FOR THE REVIEWER ROLE ONLY (#3441). A lane brief at
  # round 0 (a caller that passed no round) keeps the round-3 contract — stated as a residual, not
  # hidden: the mandate is only reachable when the caller supplies the round, which `merge-one.sh`
  # always does for a review.
  if (gr_role == "reviewer" && (gr_round + 0) >= (gr_cmp + 0) && !cmp) print "EXTERNAL-COMPARABLES"
  if (!pwsec) print "PREVIOUS-WORK-SECTION"
  else {
    if (!pwcla) print "PREVIOUS-WORK-CLAIM"
    if (!pwwip) print "PREVIOUS-WORK-WIP"
    if (!pwbr)  print "PREVIOUS-WORK-BRANCH"
    if (!pwwt)  print "PREVIOUS-WORK-WORKTREE"
    if (!pwpri) print "PREVIOUS-WORK-PRIOR"
  }
  # ⛔ ONE PASS (#4152): the block and the KEY SHAPE of the `WIP:` line it must contain are discovered in
  # the SAME edit, so they are reported in the SAME refusal — the author who is told to add the block is
  # told, in the same breath, that its `WIP:` value must carry the key. It is DELIBERATELY a separate
  # statement placed AFTER the else-block: the suite’s section-token mutant anchors on that exact line
  # and on the `else` that follows it, so folding these together would leave that mutation testing a
  # different program than the one it names.
  if (!pwsec) print "PREVIOUS-WORK-WIP"
  if (gr_mode != "all") exit
  # ⛔ EVERY `WIP:` VALUE, NEVER ONLY THE LAST (`_wv[++_wn]` above). "Last one wins" made the
  # cross-check trivially bypassable: append a second `WIP:` line and the checker abstained on it while
  # the shape check was satisfied by the first. The `_i` loop (not `_j`) is what distinguishes the
  # all-mode emitter from the wip-mode one, and the suite pins both by name.
  for (_i = 1; _i <= _wn; _i++) printf "W\t%s\t%s\n", _wkeys[_i], _wv[_i]
  for (_k in ctx) printf "C\t%s\n", _k
  print "OK\t1"
}
'


# brief_gate_repo [explicit] — WHICH repository `refs/wip/*` is read from. Resolution, in order:
#   1. the caller's explicit argument (a dispatch path that knows its repo should pass it);
#   2. `$CLAIM_REPO` — the claim registry's own repository resolution (claims.sh). ⛔ NOT a disable
#      switch: it SELECTS the repository measured, and an unusable value degrades to UNMEASURED, the
#      same direction as passing nothing;
#   3. `$REPO` — the controller's repo variable, present in the shells that dispatch lanes;
#   4. `git rev-parse --show-toplevel` of the cwd, which is the truth inside a worktree.
# Prints the path, or nothing when none is usable (the caller then reports UNMEASURED, never "none").
# A literal `-` is refused: `cd -- -` still resolves to $OLDPWD.
_brief_gate_phys() { # <path> -> physical path, or empty
  local p="${1-}"
  [ -n "$p" ] || return 0
  [ "$p" != "-" ] || return 0
  ( CDPATH= cd -P -- "$p" 2>/dev/null && pwd -P ) || true
}
brief_gate_repo() { # brief_gate_repo [explicit]
  local r="${1:-}" top=""
  # ⛔ AN EXPLICIT PATH IS TAKEN STRICTLY: a caller that names a repository it then cannot measure gets
  # UNMEASURED, never a silent fallback to some other tree. Falling back here would let a typo in a
  # dispatch path quietly measure a DIFFERENT repo and report "no rescued WIP" about it.
  if [ -n "$r" ]; then
    _brief_gate_phys "$r"
    return 0
  fi
  if [ "${CLAIM_REPO+set}" = set ]; then
    [ -n "$CLAIM_REPO" ] && _brief_gate_phys "$CLAIM_REPO"
    return 0
  fi
  if [ "${REPO+set}" = set ]; then
    [ -n "$REPO" ] && _brief_gate_phys "$REPO"
    return 0
  fi
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 0
  [ -n "$top" ] || return 0
  _brief_gate_phys "$top"
  return 0
}

# brief_gate_wip_refs <issue> [repo] — every `refs/wip/*` ref that BELONGS TO issue <issue>, one
# `<ref>\t<sha12>` per line on stdout.
# Exit: 0 the remote answered (an EMPTY answer is a real answer: no ref for this issue), 2 UNMEASURED
#       (no repository, no issue, or `git ls-remote` could not answer — never a pass, never "none").
# ⛔ THE MATCH IS THE DECLARED NAMING RULE — AND IT IS LITERALLY THE ONE #3382 ALREADY PUBLISHES.
# `refs/wip/<slug>` belongs to issue N iff N is a HYPHEN-DELIMITED SEGMENT of <slug>
# (`ai-3194` -> yes; `ai-31940` -> no; `fix-3442-nonvacuity` -> yes). That is verbatim
# `mcp-servers/orchestrator/server.py`'s `match_rule` (`str(issue) in slug.split("-")`), so the typed
# saved-work tool and this gate cannot disagree about which snapshots belong to an issue. Written as a
# segment comparison rather than a substring test on purpose: a substring would over-match
# (`fix-4242a`) and the two surfaces would then answer the same question differently.
# The rule is deliberately LOOSE about the prefix, because the 222 archives that already exist are
# named from the BRANCH (`fix-3442`, `ai-3194`, `fix-3442-nonvacuity`): a strict `issue-<N>-` prefix
# match would report every one of them as unlinked and the reader would be blind to the whole
# population it exists for. `bg-rescue-wip.sh` now writes the `issue-<N>-` form for new rescues — which
# this rule also matches, so both families are covered by one rule.
# brief_gate_bounded <secs> <cmd...> — run <cmd> under the repo ONE portable time bound (#2046),
# printing its stdout and returning its status, or 124 on a timeout.
# ⛔ IT NEVER FALLS BACK TO AN UNBOUNDED NETWORK CALL (fresh-context review of #3484, P2). The first
# draft used `timeout` when present and the BARE call otherwise — on macOS, where `timeout` ships
# nowhere and this harness runs, a black-holed origin would stall every dispatch that carries a keyed
# absence claim, with no bound at all. That is the exact defect `scripts/lib/bounded.sh` exists for, so
# the bound comes from there (one place, one order: `timeout` -> `gtimeout` -> its internal watchdog).
# With NO bounded mechanism available the answer is rc 2 — UNMEASURED, never a hang and never a pass.
brief_gate_bounded() { # brief_gate_bounded <secs> <cmd...>
  local secs="${1:-20}"; shift
  if [ -z "${BRIEF_GATE_BOUNDED_TRIED:-}" ]; then
    BRIEF_GATE_BOUNDED_TRIED=1
    local c here
    here="$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd -P)"
    # ⛔ NO `${O:-}` ROOT (review cycle 2, nit): `O` is the orchestrator STATE root (`$O/state/...`),
    # not a scripts root — a candidate that can only ever hit the wrong tree, tried first, so a state
    # dir that happened to contain `lib/bounded.sh` would shadow the repo's own copy.
    for c in "$here/lib/bounded.sh" \
             "${AGENT_INFRA_PATH:-}/scripts/lib/bounded.sh" \
             "${HOME:-}/.pi/agent/scripts/lib/bounded.sh"; do
      [ -n "$c" ] && [ -f "$c" ] || continue
      # shellcheck source=/dev/null
      . "$c" >/dev/null 2>&1 && break
    done
  fi
  declare -f tb_timeout >/dev/null 2>&1 || return 2
  tb_resolve_timeout >/dev/null 2>&1 || return 2
  local out rc
  out="$(tb_timeout "$secs" "$@" 2>/dev/null)"; rc=$?
  tb_watchdogs_reap >/dev/null 2>&1 || :
  tb_bound_cleanup >/dev/null 2>&1 || :
  [ -n "$out" ] && printf '%s\n' "$out"
  return "$rc"
}

brief_gate_wip_refs() { # brief_gate_wip_refs <issue> [repo]
  local issue="${1:-}" repo="${2:-}" out rc
  case "$issue" in ''|*[!0-9]*) printf '[brief-gate] --wip-refs needs an ISSUE NUMBER (got "%s")\n' "$issue" >&2; return 2 ;; esac
  repo="$(brief_gate_repo "$repo")"
  if [ -z "$repo" ] || [ ! -d "$repo" ]; then
    printf '[brief-gate] --wip-refs: no repository to read refs/wip from (repo=%s)\n' "${repo:-<none>}" >&2
    return 2
  fi
  # ⛔ ABSOLUTISE BEFORE ANY `cd` (fresh-context review of #3484, P2). `claims.sh` supports
  # `CLAIM_REPO="."` (a caller standing at a work-tree root), and a relative path resolved AFTER the
  # caller moved to a neutral cwd points somewhere else entirely — measured: `.` became `/tmp`, the
  # listing failed, and the handover line read UNMEASURED on a box whose origin answered fine.
  repo="$(_brief_gate_phys "$repo")"
  if [ -z "$repo" ]; then
    printf '[brief-gate] --wip-refs: the repository path could not be resolved\n' >&2
    return 2
  fi
  out="$(brief_gate_bounded 20 env GIT_TERMINAL_PROMPT=0 git -C "$repo" ls-remote --refs origin 'refs/wip/*')"; rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '[brief-gate] --wip-refs: `git ls-remote origin refs/wip/*` could not answer (rc=%s) in %s — UNMEASURED (unknown is not zero)\n' "$rc" "$repo" >&2
    return 2
  fi
  printf '%s\n' "$out" | awk -v n="$issue" '
    NF >= 2 && $2 ~ /^refs\/wip\// {
      slug = $2; sub(/^refs\/wip\//, "", slug)
      k = split(slug, seg, "-")
      for (i = 1; i <= k; i++) if (seg[i] == n) { printf "%s\t%s\n", $2, substr($1, 1, 12); break }
    }'
  return 0
}

# brief_gate_previous_work <brief-file|-> [repo] [role] — print the tokens the cross-check contributes:
# `PREVIOUS-WORK-WIP` once when ANY `WIP:` value is unkeyed for this role, and
# `PREVIOUS-WORK-WIP-CONTRADICTED<TAB>refs…` once when any issue that claims absence has a matching ref.
# Nothing when the block is consistent, unmeasurable-but-usable, or when the shape tokens already speak.
#
# ⛔ THE ABSENCE CLAIM IS THE PART *AFTER* THE KEY, NOT THE WHOLE LINE — and this is the shape the
# first draft got wrong. Reading the whole value for a `refs/wip/` substring made the MOST natural
# honest line (`issue-4242 -> none (measured: git ls-remote refs/wip/* at …)`) look like a named ref,
# so the check silently skipped exactly the briefs that did the measurement properly. The value is
# `issue-<N> -> <claim>`, and the claim is what decides: it begins `refs/wip/` ⇒ a ref is named;
# anything else (`none`, `unclaimed`, `nothing`, `-`, `refs/wip/* is empty`, a half-finished sentence)
# ⇒ a claim of absence, which is then CHECKED. No word list to defeat, no measurement note that can
# switch it off, and a GLOB is not a ref.
# brief_gate_wip_named_ref <value-lowercased> <issue> — does this `WIP:` value NAME a concrete
# `refs/wip/<slug>` ref that belongs to <issue>? 0 = yes (the claim is a named ref, nothing to check),
# 1 = no (the claim is a claim of ABSENCE, and it must be measured against `refs/wip/*`).
# ⛔ FAIL-CLOSED IN THREE DIRECTIONS, each one measured against a real over-admission:
#   1. a GLOB (`refs/wip/*`) is not a ref — `refs/wip/* is empty` begins with `refs/wip/` and used to
#      switch the check OFF, so the most honest possible way to say "I looked and there is nothing"
#      read as a named ref;
#   2. an ABSENCE CUE BEFORE the ref token (`none`, `unclaimed`, `nothing`, `empty`, a standalone `no`)
#      wins — `WIP: none for issue-4242 (checked refs/wip/*)` must still contradict — while a cue
#      AFTER it (`… refs/wip/issue-4242-first-attempt (no other refs)`) must not;
#   3. the ref must NAME the issue as a `-`/`/`-delimited SEGMENT, not as a substring (`fix-4242a` is
#      not issue 4242).
brief_gate_wip_named_ref() { # <value> <issue>
  local v="${1:-}" n="${2:-}" before rest ref _own=1 _r="" _s=""
  case "$v" in *refs/wip/*) : ;; *) return 1 ;; esac
  before="${v%%refs/wip/*}"
  case "$before" in
    *none*|*unclaimed*|*nothing*|*empty*|*'no '*) return 1 ;;
  esac
  rest="${v#*refs/wip/}"
  ref="${rest%%[[:space:]]*}"
  # ⛔ DECORATION AROUND THE REF IS NOT A GLOB (fresh-context review cycle 2, P3 — measured). The callers
  # strip wrappers at the ENDS of the whole value, but a wrapper AROUND the token —
  # `issue-4242 -> **refs/wip/<slug>** (read it, superseded)` — survived into `ref` as `…<slug>**`, and
  # the glob test below then treated a NAMED ref as a claim of absence: the author was refused for
  # contradicting the snapshot they had just named. Stripping `*`, `_` and backtick from the token's
  # ENDS keeps a REAL glob a glob (`refs/wip/*` strips to an empty token → still a claim of absence).
  ref="$(printf '%s' "$ref" | sed -E 's/^[*_`]+//; s/[*_`]+$//')"
  case "$ref" in ''|*'*'*|*'?'*|*'['*) return 1 ;; esac
  # trailing punctuation is not part of the ref (`refs/wip/fix-1,` / `… @ <sha>,`)
  while [ -n "$ref" ]; do
    case "$ref" in
      *[.,:\)\'\"]|*';') ref="${ref%?}" ;;
      *) break ;;
    esac
  done
  [ -n "$ref" ] || return 1
  # ⛔ HYPHEN SEGMENTS, THE SAME RULE (review cycle 3, P2). `${ref//-//}` rewrites ONLY hyphens, so a
  # slash-separated slug stays one segment — which is the published rule — but the test below must not
  # read `/` as a boundary either: `/fix/7777` becomes `/fix/7777/`, whose segment is `fix/7777`, not
  # `7777`. Splitting on hyphens and comparing whole segments says that unambiguously.
  # ⛔ A SUBSTRING TEST IS NOT A SEGMENT TEST, AND `/` IS NOT A SEPARATOR (review cycle 3, P2). The
  # obvious `case "-${ref}-" in *"-${n}-"*)` matched `-7777-` INSIDE `-fix/7777-`, so a slash slug the
  # published rule assigns to NO issue was read as that issue's own ref and switched the check off.
  # This walks the HYPHEN-SPLIT segments, which is exactly `brief_gate_wip_refs`'s `split(slug, seg, "-")`
  # plus `seg[i] == n`.
  _own=1
  _r="$ref"
  while [ -n "$_r" ]; do
    case "$_r" in
      *-*) _s="${_r%%-*}"; _r="${_r#*-}" ;;
      *)   _s="$_r"; _r="" ;;
    esac
    if [ "$_s" = "$n" ]; then _own=0; break; fi
  done
  [ "$_own" -eq 0 ] && return 0
  return 1
}

# brief_gate_eval_wip <repo> <role> <wip-records> <ctx-records> — the CROSS-CHECK, over the records the
# ONE parser already produced. Prints `E<TAB><rule><TAB><message>` for each normalisation it applied,
# and the canonical tokens (`PREVIOUS-WORK-WIP`, `PREVIOUS-WORK-WIP-CONTRADICTED<TAB>refs…`).
#
# ⛔ ZERO SECOND PARSE (#4350). The values, and the keys embedded in each value, come from
# `BRIEF_GATE_PARSE_AWK` — the same pass that decided the shape flag. The old design re-derived keys
# here with its own regexes, which is precisely the RFC 9413 parser-split fail-open class (#3484 cycle
# 3, #3621 cycles 2-3): shape satisfied by one recognizer, cross-check silent under the other.
#
# ⛔ THE ABSENCE CLAIM IS THE PART *AFTER* THE KEY, NOT THE WHOLE LINE. Reading the whole value for a
# `refs/wip/` substring made the MOST natural honest line (`issue-4242 -> none (measured: git ls-remote
# refs/wip/* at …)`) look like a named ref, so the check silently skipped exactly the briefs that did
# the measurement properly. The value is `issue-<N> -> <claim>`, and the claim is what decides.
#
# ⛔ FOUR-STEP CLASSIFICATION, and steps 3 and 4 exist because AX #10183 Rule 1 cuts BOTH ways: a value
# that carries a resolvable key ANYWHERE (`WIP: none for #4350`) or a PREVIOUS WORK block that names
# exactly ONE key (`BRANCH: fix/4350-x` + `WIP: none for this branch`) is legible intent, and refusing
# it was refusals 4-6 in #4350. Cardinality is the whole safety property: ZERO or TWO distinct keys
# refuse, because a guess would be the gate inventing meaning.
brief_gate_eval_wip() { # brief_gate_eval_wip <repo> <role> <wip-records> <ctx-records>
  local repo="${1:-}" role="${2:-lane}" wrecs="${3:-}" crecs="${4:-}"
  # ⛔ EVERY NAME IS INITIALISED, AND THAT IS A CORRECTNESS REQUIREMENT, NOT TIDINESS. `local nkeys`
  # leaves the name UNSET in bash, so the first `"$nkeys"` aborts the function under `set -u` — and
  # because the caller runs this inside a command substitution, the abort produced an EMPTY token
  # list, which `brief_gate_verify` read as "nothing missing" ⇒ rc 0 on a brief it never finished
  # checking. Measured by fresh-context review cycle 3: `nkeys: unbound variable` on stderr,
  # `--check` rc 0. Initialising them is what makes the fail-closed contract hold in practice.
  local line="" body="" keys="" val="" vlow="" nval="" head="" issue="" rest="" claim=""
  local ref="" num="" nkeys=0 onlykey="" onlyctx="" nctx=0 ck=""
  local unkeyed=0 issues="" evidence="" ctxkeys=""
  [ -n "$wrecs" ] || return 0            # no WIP line at all: the SHAPE token already refuses
  # the structured context keys (CLAIM / BRANCH / WORKTREE), already deduped by the parser
  if [ -n "$crecs" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      ctxkeys="${ctxkeys}${ctxkeys:+ }${line#C"$_tab"}"
    done <<< "$crecs"
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    body="${line#W"$_tab"}"
    keys="${body%%"$_tab"*}"
    val="${body#*"$_tab"}"
    if [ -z "$val" ]; then unkeyed=1; continue; fi
    # ⛔ THE KEY IS FOLDED TOO (review of #3621, nit). The LABEL was always case-insensitive, so
    # `WIP: Issue-4242 -> none` was refused while `WIP:` was accepted — an asymmetry no author can be
    # expected to guess.
    vlow="$(printf '%s' "$val" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')"
    # ── ONE NORMALISATION, THEN ONE CLASSIFICATION, THEN ONE CLAIM READ (review of #3621, cycles 2-4).
    # An arm per key form meant every form the arms did not name fell through to the unfilled-slot
    # branch and was keyed-but-UNCHECKED (`issue-<4242>`, then `issue-<#4242>`, then a bracket with no
    # `>` at all). So the bracket forms are canonicalised FIRST, into `issue-<digits> -> <claim>`.
    # ⛔ THE KEY PART IS CUT AT THE ARROW BEFORE THE BRACKET IS LOOKED FOR, and ONLY at an ARROW: the
    # bracket search must not see the `-` and `>` of `->` (the canonical `issue-<N> -> refs/wip/<ref>`
    # was read as a CLOSED bracket whose content is `n`, i.e. malformed, and the gate refused its own
    # canonical block) — while cutting at `:` or `—` would split `issue-<see: 4242> -> none` into
    # `issue-slot`, the unchecked arm, which is the hole this whole file exists to close.
    nval="$vlow"
    head="${nval%%->*}"
    head="${head%%→*}"
    case "$head" in
      issue-"<"*">"*|pr-"<"*">"*)
        # ⛔ THE TAIL IS WHAT FOLLOWS THE BRACKET CLOSE, NOT WHAT FOLLOWS THE ARROW (review of #3621,
        # cycle 8, P2; the mechanism corrected in cycle 12). `head` stops at the arrow, so deriving the
        # tail from it truncates the claim on `issue-<4242> -> refs/wip/<ref>` to a bare space, leaving
        # `claim` empty and REFUSING an honest brief with "read the ref you already named".
        after="${nval#*-<}"
        inner="${after%%>*}"
        tail="${after#*>}"
        num="$(printf '%s' "$inner" | sed -E 's/^[^0-9]*//; s/[^0-9].*$//')"
        case "$head" in
          # 1. A bracket carrying a NUMBER anywhere inside it is KEYED BY THAT NUMBER — the first digit
          #    run, never the concatenation of every run (a key that does not exist measured nothing).
          # 2. A bracket carrying NO DIGITS is the UNFILLED SLOT (`issue-<N>` — a CLOSED bracket — is
          #    exactly what the canonical block ships, so the gate cannot refuse its own advice).
          # 3. The number is joined to the tail WITH A SEPARATOR, and it IS load-bearing on ONE carrier:
          #    `issue-<4242>4242> -> none`, where `tail` is `4242> -> none` and without the separator the
          #    key is the CONCATENATION `42424242` — a key that does not exist — so the contradicted
          #    claim is ADMITTED (measured: separator-revert 0, reddening H61 and nothing else).
          issue-*) if [ -n "$num" ]; then nval="issue-$num $tail"; else nval="issue-slot"; fi ;;
          *)       if [ -n "$num" ]; then nval="pr-$num $tail";    else nval="pr-slot";    fi ;;
        esac ;;
      issue-"<"*|pr-"<"*)
        # an UNTERMINATED bracket still carries a number: key it, and treat the rest as an ABSENCE
        # claim (a named ref cannot be parsed out of it reliably, and refusing is the fail-closed end).
        num="$(printf '%s' "${head#*-<}" | sed -E 's/^[^0-9]*//; s/[^0-9].*$//')"
        case "$head" in
          issue-*) if [ -n "$num" ]; then nval="issue-$num ->"; else nval="issue-slot"; fi ;;
          *)       if [ -n "$num" ]; then nval="pr-$num ->";    else nval="pr-slot";    fi ;;
        esac ;;
    esac
    # ⛔ THE VALUE'S OWN KEY CARDINALITY, COMPUTED ONCE, BEFORE ANY ARM (fresh-context review cycle 2,
    # P2 — measured). It used to be computed inside the `*)` arm only, so the OTHER arms saw `nkeys=0`
    # and a two-key value was refused in one spelling (`none for #4242 and #99999`) and ADMITTED in the
    # canonical one (`issue-99999 -> none, and #4242 too`). One number, one answer.
    nkeys=0; onlykey=""
    if [ -n "$keys" ]; then
      case "$keys" in *,*) nkeys=2 ;; *) nkeys=1; onlykey="$keys" ;; esac
    fi
    case "$nval" in
      # ── STEP 2: the position-0 canonical / bracket / `keyless` fast path (silent, unchanged).
      issue-[0-9]*)
        # ⛔ TWO OR MORE DISTINCT KEYS ARE AN AMBIGUITY ON THIS SPELLING TOO (fresh-context review
        # cycle 2, P2 — measured). `WIP: issue-99999 -> none, and #4242 too` was ADMITTED at rc 0 while
        # the identical pair without the leading key (`WIP: none for #4242 and #99999`) was refused:
        # the cardinality rule holds on the spelling every brief actually uses, or it does not hold.
        if [ "$nkeys" -ge 2 ]; then unkeyed=1; continue; fi
        issue="${nval#issue-}"; issue="${issue%%[!0-9]*}"
        # ⛔ DROP `rest="${rest#*>}"` (#4350). Cutting the claim at the first `>` was wrong twice: it
        # turned `WIP: issue-4242 — none (see -> refs/wip/...)` into a NAMED ref (fail-open) by cutting
        # inside the arrow, and it was unnecessary after the bracket normalisation above, which already
        # consumed the `>`. The claim is what follows the KEY, minus one leading claim separator.
        rest="${nval#issue-"$issue"}"
        claim="$(printf '%s' "$rest" | sed -E 's/^[[:space:]]*(->|→|:|—|–|--?)?[[:space:]]*//')"
        claim="$(printf '%s' "$claim" | sed -E 's/[[:space:]].*$//')"
        # ⛔ A DECORATED CLAIM IS STILL A CLAIM (fresh-context review cycle 2, P3 — measured). `_undress`
        # only strips wrappers at the ENDS of the whole value, so a wrapper AROUND the ref —
        # `issue-4242 -> **refs/wip/<ref>** (read it, superseded)` — left `**refs/wip/…` as the claim,
        # which is not `refs/wip/*`, so a brief that NAMED its ref was refused for contradicting it. The
        # strip is decoration-only, so `**none**` stays an absence claim (`none`) and the direction that
        # refuses is preserved.
        claim="$(printf '%s' "$claim" | sed -E 's/^[*_`]+//; s/[*_`]+$//')"
        # ⛔ A NAMED REF MUST BELONG TO *THIS* ISSUE, HERE TOO (fresh-context review cycle 2, P2 —
        # measured). This arm accepted ANY concrete `refs/wip/<slug>`, so `issue-4242 ->
        # refs/wip/fix-4243-other-work` switched the check off while the IDENTICAL claim written the
        # embedded way (`none for #4242 (I believe refs/wip/fix-4243-other-work …)`) was measured and
        # refused. One question, one answer: `brief_gate_wip_named_ref` is the ownership test, and a ref
        # that does not name this issue is treated as a claim of ABSENCE — which then runs the
        # cross-check and refuses only if a snapshot for THIS issue really exists.
        if brief_gate_wip_named_ref "$vlow" "$issue"; then :; else issues="${issues:+$issues }$issue"; fi
        ;;
      issue-slot)
        # ⛔ THE SLOT MEANS "NO KEY OF ITS OWN" — NOT "NO KEY ANYWHERE" (fresh-context review cycle 2, P1
        # — measured). The canonical block ships `WIP: issue-<N> -> …` so the gate cannot refuse its own
        # advice, and THAT value carries no digits, so admitting it costs nothing. But a slot-shaped line
        # whose value also names an issue was ADMITTED with the parser's extracted key THROWN AWAY —
        # measured rc 0 with `W<TAB>issue-4242<TAB>issue-<N> -> none for #4242` in the very record that
        # proves the key was found, while the same claim without the slot prefix was refused. So an
        # EMPTY key list is the unfilled slot and is admitted; a non-empty one is a real key and is
        # cross-checked like any other.
        # ⚠️ STATED RESIDUAL, unchanged and now NARROWER: a pasted, unfilled slot with NO key in the value
        # is still admitted even when `CLAIM:`/`BRANCH:` name a resolvable issue. Inferring there would
        # refuse the template this file hands the author whenever a snapshot exists for that branch's
        # issue — a false block on the gate's own canonical advice — so the slot wins. The residual is
        # named in the file header; it is not a protection.
        if [ "$nkeys" -ge 2 ]; then unkeyed=1
        elif [ "$nkeys" -eq 1 ]; then
          case "$onlykey" in
            issue-[0-9]*) num="${onlykey#issue-}"
                          brief_gate_wip_named_ref "$vlow" "$num" || issues="${issues:+$issues }$num" ;;
            *) unkeyed=1 ;;
          esac
        fi
        ;;
      pr-slot|pr-[0-9]*)
        # ⛔ THE `pr-` ARM IS NOT EXEMPT FROM THE TWO RULES THE `issue-` ARMS ENFORCE (review cycle 3, P2
        # — measured). It used to be a ROLE TEST and nothing else, so `pr-4242 -> none, and #99999 too`
        # was ADMITTED for a fixer while the byte-equivalent `issue-` ambiguity was refused — and
        # `pr-<N> -> none for #4242` DROPPED the issue key the value really carries.
        # ⚠️ THE CARDINALITY IS COUNTED OVER *ISSUE* KEYS ONLY, and that is not a loophole: a fixer
        # legitimately writes `pr-<N> -> none, issue-<M>` (the PR and the issue it closes are DIFFERENT
        # kinds and not an ambiguity), while two DISTINCT issue keys are. `pr-` keys stay unmeasured
        # against `refs/wip/*` — the documented residual (a), unchanged.
        if [ "$role" != "fixer" ] && [ "$role" != "reviewer" ]; then unkeyed=1; continue; fi
        case ",$keys," in
          *,issue-*)
            num="$(printf '%s' "$keys" | tr ',' '
' | grep -c '^issue-[0-9]' 2>/dev/null || true)"
            [ -n "$num" ] || num=0
            if [ "$num" -ge 2 ]; then unkeyed=1
            elif [ "$num" -eq 1 ]; then
              num="$(printf '%s' "$keys" | tr ',' '
' | sed -n 's/^issue-//p' | head -1)"
              [ -n "$num" ] || unkeyed=1
              [ -z "$num" ] || { brief_gate_wip_named_ref "$vlow" "$num" || issues="${issues:+$issues }$num"; }
            fi ;;
        esac
        ;;
      # ⛔ ANY WHITESPACE SEPARATES `keyless` FROM ITS REASON — NOT JUST A SPACE (cycle 12 review, P2).
      # The predicate is "separator, then real text after it", so `keyless` and `keylessfoo` stay
      # REFUSED. ⛔ IT IS DELIBERATELY STRICTER THAN `origin/main` ON ONE EXOTIC CARRIER: main's
      # `[^ \t]` treated a lone VT/FF as a "reason", this arm does not — the fail-CLOSED direction,
      # recorded so a later reader does not "restore parity" by widening it back. `(H51c)` is the ADMIT
      # row and `(H51d)` the parity row: a separator followed by WHITESPACE ONLY must still be refused,
      # and its carrier is a byte the value reader's trim KEEPS — that trim is `[ \t]+`, so a
      # space/tab-only value collapses to bare `keyless` and asserts nothing new. CR survives, and with
      # it the plausible simplification `[[:space:]]*[![:space:]]*` → `[[:space:]]*` is KILLED
      # (`keyless<CR>` 80 → 0) while the bare-`keyless` row alone cannot kill it.
      keyless*)
        rest="${nval#keyless}"
        case "$rest" in [[:space:]]*[![:space:]]*) : ;; *) unkeyed=1 ;; esac ;;
      *)
        # ⛔ A MALFORMED EXPLICIT KEY IS NEVER SILENTLY OVERRIDDEN: `issue-slot4242` (an author-spellable
        # route to the unchecked arm WITH a number in it) and `pr-<N>x` stay REFUSED.
        case "$nval" in issue-*|pr-*) unkeyed=1; continue ;; esac
        if [ "$nkeys" -eq 1 ]; then
          # ── STEP 3: a single resolvable key EMBEDDED in the `WIP:` value (`WIP: none for #4350`).
          case "$onlykey" in
            issue-[0-9]*)
              num="${onlykey#issue-}"
              printf 'E\twip-key-embedded\tbrief-gate: normalised WIP key issue-%s from the WIP value\n' "$num"
              brief_gate_wip_named_ref "$vlow" "$num" || issues="${issues:+$issues }$num" ;;
            pr-[0-9]*)
              case "$role" in
                fixer|reviewer) printf 'E\twip-key-embedded\tbrief-gate: normalised WIP key %s from the WIP value\n' "$onlykey" ;;
                *) unkeyed=1 ;;
              esac ;;
            *) unkeyed=1 ;;
          esac
        elif [ "$nkeys" -ge 2 ]; then
          # ⛔ TWO OR MORE DISTINCT KEYS INSIDE ONE `WIP:` VALUE IS AN AMBIGUITY, AND STEP 4 IS NOT AN
          # EXCUSE FOR IT (fresh-context review of this PR, P1 — measured). The first version sent
          # `nkeys=2` down the SAME `else` as `nkeys=0`, so the value's own keys were silently DROPPED
          # and the gate guessed from `CLAIM:`/`BRANCH:`/`WORKTREE:` instead: a `WIP:` naming both
          # `issue-4242` (which HAS a rescued snapshot) and `issue-99999` was ADMITTED at rc 0 with a
          # cheerful "inferred issue-99999", and `refs/wip/*` was never measured for 4242 — the
          # shape-satisfied-checker-silent fail-open (#3484/#3621) this whole change exists to make
          # structurally impossible. Cardinality is the safety property and it is symmetric: the gate
          # does not get to prefer the context key over the one the author wrote first.
          unkeyed=1
        else
          # ── STEP 4: ZERO keys of its own — infer from PREVIOUS WORK, but ONLY when it names exactly
          # ONE distinct structured key. Two keys is an ambiguity the gate must not resolve by guessing.
          nctx=0; onlyctx=""
          for ck in $ctxkeys; do nctx=$((nctx + 1)); onlyctx="$ck"; done
          if [ "$nctx" -eq 1 ]; then
            case "$onlyctx" in
              issue-[0-9]*)
                num="${onlyctx#issue-}"
                printf 'E\twip-key-inferred\tbrief-gate: normalised WIP key issue-%s inferred from PREVIOUS WORK (CLAIM/BRANCH/WORKTREE)\n' "$num"
                brief_gate_wip_named_ref "$vlow" "$num" || issues="${issues:+$issues }$num" ;;
              pr-[0-9]*)
                case "$role" in
                  fixer|reviewer) printf 'E\twip-key-inferred\tbrief-gate: normalised WIP key %s inferred from PREVIOUS WORK\n' "$onlyctx" ;;
                  *) unkeyed=1 ;;
                esac ;;
              *) unkeyed=1 ;;
            esac
          else
            unkeyed=1
          fi
        fi
        ;;
    esac
  done <<< "$wrecs"
  [ "$unkeyed" -eq 0 ] || printf 'PREVIOUS-WORK-WIP\n'
  [ -n "${issues// /}" ] || return 0
  repo="$(brief_gate_repo "$repo")"
  if [ -z "$repo" ] || [ ! -d "$repo" ]; then
    printf '[brief-gate] PREVIOUS WORK: refs/wip was NOT measured (no repository resolvable from here) — admitting the brief; the claim that #%s has no rescued WIP is UNVERIFIED.\n' "$(printf '%s' "$issues" | tr ' ' ',')" >&2
    return 0
  fi
  for issue in $(printf '%s\n' $issues | sort -u); do
    refs="$(brief_gate_wip_refs "$issue" "$repo" 2>/dev/null)"; local rc=$?
    if [ "$rc" -ne 0 ]; then
      printf '[brief-gate] PREVIOUS WORK: refs/wip could not be read for #%s — the claim that none exists is UNVERIFIED (admitted; see --wip-refs).\n' "$issue" >&2
      continue
    fi
    rest="$(printf '%s\n' "$refs" | awk 'NF >= 1 { printf "%s%s", (n++ ? "," : ""), $1 }')"
    [ -n "$rest" ] && evidence="${evidence}${evidence:+, }${rest}"
  done
  [ -n "$evidence" ] && printf 'PREVIOUS-WORK-WIP-CONTRADICTED\t%s\n' "$evidence"
  return 0
}

# brief_gate_previous_work <brief-file|-> [repo] [role] — the BACK-COMPAT wrapper. It runs the one
# parser in `wip` mode, delegates to `brief_gate_eval_wip`, and STRIPS the `E<TAB>` echo records so a
# caller that only wants canonical missing tokens (any caller written before #4350) keeps getting
# exactly what it got before. New callers use `brief_gate_eval_wip` directly, off the shared pass.
brief_gate_previous_work() { # brief_gate_previous_work <file|-> [repo] [role]
  local f="${1:--}" repo="${2:-}" role="${3:-lane}" tmpf="" out="" line wrecs="" crecs=""
  if [ "$f" = "-" ]; then
    tmpf="$(mktemp "${TMPDIR:-/tmp}/brief-gate.XXXXXX" 2>/dev/null)" || return 0
    cat > "$tmpf"
    f="$tmpf"
  fi
  out="$(awk -v gr_mode=wip -v gr_role="$role" -v gr_round=0 -v gr_cmp="$BRIEF_GATE_COMPARABLE_ROUND" "$BRIEF_GATE_PARSE_AWK" "$f" 2>/dev/null)"
  if [ -n "$out" ]; then
    while IFS= read -r line; do
      case "$line" in
        W"$_tab"*) wrecs="${wrecs}${wrecs:+$'\n'}$line" ;;
        C"$_tab"*) crecs="${crecs}${crecs:+$'\n'}$line" ;;
      esac
    done <<< "$out"
  fi
  [ -n "$tmpf" ] && rm -f "$tmpf"
  [ -n "$wrecs" ] || return 0
  brief_gate_eval_wip "$repo" "$role" "$wrecs" "$crecs" | awk -v t="$_tab" 'index($0, "E" t) != 1'
  return 0
}

# brief_gate_mutation_missing <brief-or-artifact-file|-> — the NON-VACUITY contract alone (#3442),
# with NO research requirement. This is the verb `record-review.sh` calls on a review ARTIFACT: an
# artifact is not a brief, so asking it for `RESEARCH FIRST` would refuse every honest review. One
# parser, two consumers, so the shape the brief teaches and the shape the record demands cannot
# drift apart.
brief_gate_mutation_missing() { # brief_gate_mutation_missing <file|->
  local f="${1:--}"
  if [ "$f" != "-" ] && { [ ! -e "$f" ] || [ ! -r "$f" ]; }; then
    printf 'NO-FILE\n'
    return 0
  fi
  if [ "$f" = "-" ]; then
    awk "$BRIEF_GATE_MUTATION_AWK"
  else
    awk "$BRIEF_GATE_MUTATION_AWK" "$f"
  fi
}


# ── THE NON-VACUITY PARSER (#3442) ────────────────────────────────────────────
# Deliberately a SEPARATE program from the one above, for two reasons that are both load-bearing:
#
#   1. IT MUST READ THE WHOLE INPUT BEFORE IT DECIDES, and the research parser must not. The same
#      program is run over a reviewer's BRIEF (real newlines) and over a review ARTIFACT as
#      `record-review.sh` reads it — a GitHub comment body arrives @tsv-ESCAPED, so its newlines are
#      the two literal characters `\` + `n` and the whole comment is ONE awk record. A line-oriented
#      scan would then never see a heading at a line start and would refuse every honest artifact.
#      So this program buffers, un-escapes `\n`, and re-scans: one code path, both carriers.
#      (The sibling file already paid for this lesson — `verify_review_evidence`'s record-marker arm
#      had to widen `^` to `(^|\\n)` for exactly this reason.)
#   2. The research schema must keep behaving EXACTLY as it does today. Wrapping two contracts in one
#      END block is how a change to one silently re-opens the other.
#
# Globals: `sec` (the heading exists), `none` (a NO NEW ASSERTIONS claim with a reason), `hdr` (a
# table header naming assertion + mutant + reddened), `hl` (the header's LINE index, so a header can
# never count as its own data row), `row` (a data row BELOW the header with >=3 non-empty cells) and
# `fence` (inside a ``` block — quoted material, never a claim).
# Tokens are printed only when the contract is unmet, one per line, so the caller can teach each.
# shellcheck disable=SC2016
BRIEF_GATE_MUTATION_AWK='
function _cells(s, arr,   n, i, x, k, tmp) {
  n = split(s, tmp, "|"); k = 0
  for (i = 1; i <= n; i++) {
    x = tmp[i]
    gsub(/^[ \t`*_]+/, "", x); gsub(/[ \t`*_]+$/, "", x)
    if (length(x) > 0) { k++; arr[k] = x }
  }
  return k
}
# ── THE DECORATION STRIP, ONE HOME (#3442 review cycle 4, P1 — FAIL-OPEN). A reviewer DECORATES a
# label (`**NO NEW ASSERTIONS:**`, `*NO NEW ASSERTIONS: docs-only*`, a bullet), so the wrappers must
# come off BOTH ends before the reason is measured. Stripping only the LEADING `**` left the CLOSING
# `**` as the "reason", so an exemption carrying NO reason at all satisfied `length(r) > 0` and minted
# a clean record with neither a table nor a justification; and the one-sided strip REFUSED an honest
# decorated line (a false block). One function, so a single mutant can revert the whole rule.
function _undress(s) {
  gsub(/^[ \t*_`]+/, "", s); gsub(/[ \t*_`]+$/, "", s)
  return s
}
# ── THE @tsv REVERSAL, IN ONE PASS (#3442 review, P1/P2). `evidence_fetch` hands this program a
# `jq @tsv` body, which escapes BACKSLASH, TAB, NEWLINE and CARRIAGE RETURN. Reversing them with
# successive gsubs is wrong in both directions: `\\n` (a literal backslash the author typed before
# an n) would become a newline, and a real `\r` left escaped keeps its two characters, so a
# `|---|\r` RULE is not an all-separator row and becomes the DATA row. One left-to-right scan gets
# every pair right, and unknown escapes pass through unchanged.
function _unescape(s,   out, i, n, c, nx) {
  out = ""; n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\\" && i < n) {
      nx = substr(s, i + 1, 1)
      if (nx == "\\") { out = out "\\"; i++; continue }
      if (nx == "n")  { out = out "\n"; i++; continue }
      if (nx == "r")  { out = out "\r"; i++; continue }
      if (nx == "t")  { out = out "\t"; i++; continue }
    }
    out = out c
  }
  return out
}
BEGIN { buf = ""; ins = 0; depth = 0; sec = 0; none = 0; hdr = 0; row = 0; fence = 0; hl = 0; indx = 0; slot = 0 }
{ buf = buf $0 "\n" }
END {
  if (length(buf) == 0) { print "EMPTY"; exit }
  # @tsv reverses here, not in the caller: a consumer that un-escaped first would be a SECOND
  # definition of the artifact format, and the two would drift.
  # ⛔ AND THE ESCAPED CARRIER IS DETECTED, NEVER ASSUMED. An HONEST artifact may carry a literal
  # backslash-n inside a cell (a mutant that edits a newline is a normal mutant). Un-escaping a REAL
  # multi-line body would turn that cell into a line break, split the row, and REFUSE a reviewer
  # whose row is right there — a false block whose message names the wrong cause. So the reversal
  # runs only when the body is ONE record, which is exactly what `jq @tsv` produces.
  nraw = split(buf, RAW, "\n")
  if (nraw == 1 || (nraw == 2 && RAW[2] == "")) buf = _unescape(buf)
  nl = split(buf, L, "\n")
  for (i = 1; i <= nl; i++) {
    # ⛔ CR BEFORE ANYTHING ELSE: a body that travelled through a CRLF carrier has a trailing \r on
    # every line, and `|---|\r` is not an all-separator row to the regex below — so the rule would
    # become the DATA row and a header-plus-rule table would be admitted (fresh-context review, P1).
    line = L[i]; sub(/\r$/, "", line)
    # ── INDENT IS MEASURED IN COLUMNS, NOT CHARACTERS (review cycle 7, P2 — FAIL-OPEN). CommonMark
    # expands a TAB to the next 4-COLUMN stop, so `" \t"` and `"  \t"` are four columns of indent —
    # an indented CODE BLOCK to every renderer — while a character test saw two or three characters and
    # let the copied exemption go LIVE. The miss set was non-monotonic (more indentation was caught,
    # less was not), which is the shape of a rule that is measuring the wrong thing. So the leading
    # whitespace is expanded ONCE here, and every indent decision below reads the expansion.
    lw = ""; col = 0; ln = length(line)
    for (q = 1; q <= ln; q++) {
      c = substr(line, q, 1)
      if (c == " ") { lw = lw " "; col++; continue }
      if (c == "\t") { for (tw = 4 - (col % 4); tw > 0; tw--) { lw = lw " "; col++ } continue }
      break
    }
    lrest = substr(line, q); icol = length(lw)
    # ⛔ AN INDENTED CODE BLOCK IS QUOTED TOO (4+ COLUMNS, CommonMark), AND IT IS TESTED BEFORE THE
    # FENCE. The reviewer is handed a filled row to copy, so an indented paste must not satisfy the
    # contract — and a fence line INDENTED BY FOUR is quoted code rather than a fence, so testing the
    # fence first let an indented fence line INSIDE an open fence close it and re-open the live region
    # (review cycle 4, P2).
    if (icol >= 4) {
      # ⛔ AN INDENTED EXEMPTION IS QUOTED — AND THE REFUSAL MUST SAY SO (review cycles 5-7, P2). The
      # canonical block shows the `NO NEW ASSERTIONS:` shape as an INDENTED code block so that pasting
      # the block cannot exempt the artifact pasted from it. The cost is that a reviewer who copies the
      # shape faithfully writes a line this program skips, and the refusal then said "your table
      # header must name assertion, mutant and reddened" — a cause to look for and NOT FIND. Remember
      # it, so the refusal can name what happened. `indx` is SECTION-scoped and fence-aware, so an
      # appendix or a quoted line cannot lend its diagnosis to the mutation section.
      # ⛔ SEPARATOR-NORMALISED (#4350), so the INDENTED diagnostic does not become a false block for
      # an author who wrote `**NO NEW ASSERTIONS** — docs-only` (bold wrap, em dash) at 4 columns: the
      # refusal must name the INDENT, which is the real cause, not a missing column. All seven
      # delimiters the brief schema accepts are accepted here too.
      if (ins && !fence && tolower(lrest) ~ /^[*_`]*no new assertions[*_`]*[ \t]*(:|—|–|->|=>|→|[ \t]+--?([ \t]|$))/) indx = 1
      continue
    }
    # ⛔ A FENCED BLOCK IS QUOTED MATERIAL, NEVER THE CLAIM ITSELF (#3442 review, P2). The reviewer is
    # HANDED a filled worked row (`--mutation-section`) and both SKILL.md templates carry one, so
    # "paste the shape I was given" inside a fence is exactly the fabricated-but-shaped block this
    # contract exists to refuse. Fence state is tracked before any section logic, so a fenced heading
    # cannot open the section either. An UNBALANCED fence swallows the rest of the artifact, which
    # fails CLOSED (no heading/rows ⇒ refused) — the safe direction, stated so it is not a surprise.
    # (No apostrophes in this program: it is a single-quoted bash string.)
    # ⛔ AND A FENCE IS CLOSED ONLY BY ITS OWN CHARACTER, IN A RUN AT LEAST AS LONG (review cycles
    # 4-6). `fence` used to be ONE boolean toggled by EITHER character, so a `~~~` line inside a ```
    # block re-opened the live region. Then the character alone closed on a fenced command INSIDE the
    # block, and requiring only a blank tail refused a LEGAL LONGER closer. Both CommonMark rules are
    # needed: no info string on the closer, and the closer >= the opener.
    if (match(lrest, /^(```|~~~)/)) {
      fc = substr(lrest, RLENGTH - 2, 1)
      flen = 0
      for (k = RLENGTH - 2; substr(lrest, k, 1) == fc; k++) flen++
      rest = substr(lrest, k)
      if (!fence) { fence = 1; fencec = fc; fencelen = flen }
      else if (fc == fencec && flen >= fencelen && rest ~ /^[ \t]*$/) fence = 0
      continue
    }
    if (fence) continue
    nh = 0
    # A MARKDOWN HEADING MAY BE INDENTED BY UP TO THREE COLUMNS. Refusing an indented `## MUTATION
    # ATTRIBUTION` deadlocks an honest verdict until it is reflowed, which is a false block. Four or
    # more columns is a CODE BLOCK and was already skipped above, so no `sind` test is needed here.
    # ⛔ COMMONMARK §4.2 (#4350), INTERVAL-FREE: a heading is 1-6 `#` followed by a space, a tab or end
    # of line. Without it a wrapped reference at COLUMN 0 (`#2866 …`) inside `## MUTATION ATTRIBUTION`
    # was read as a heading, closed the section, and refused a reviewer whose block was right there.
    if (match(lrest, /^#+/) && RLENGTH <= 6) {
      _ah = substr(lrest, RLENGTH + 1, 1)
      if (_ah == "" || _ah == " " || _ah == "\t" || _ah == "\r") { nh = RLENGTH; htxt = tolower(substr(lrest, RLENGTH + 1)) }
    }
    # A heading at or above the section closes it (subsections stay inside it).
    if (ins && nh > 0 && nh <= depth) ins = 0
    if (!ins && nh > 0 && htxt ~ /^[ \t]*mutation[ -]attribution/) { ins = 1; depth = nh; sec = 1; indx = 0; slot = 0; continue }
    if (!ins) continue

    l = line
    # ⛔ BLOCKQUOTE MARKERS COME OFF FIRST (review cycle 4, P2 — FAIL-OPEN). The first "cell" of a
    # quoted table was the `>` marker, so `allsep` was false and the `|---|` RULE became the DATA row: a
    # header-plus-rule table carrying no attribution at all was ADMITTED, because the marker defeated
    # the one check that refuses a rule-as-row. A reviewer quoting their OWN table must be judged on
    # the table, so the marker is stripped rather than the line skipped.
    bq = 1
    while (bq) { bq = sub(/^[ \t]*>[ \t]?/, "", l) }
    sub(/^[ \t]+/, "", l)
    sub(/^[-*+][ \t]+/, "", l)
    # ⛔ THE EXEMPTION IS MEASURED AFTER `_undress` (review cycle 4, P1 — FAIL-OPEN): see that
    # function for the two directions a one-sided strip gets wrong. The `[^:]` split keeps a URL later
    # in the line from being read as the label.
    nn = _undress(l)
    # ⛔ SEPARATOR-NORMALISED, WITH AN OPTIONAL CLOSING ORNAMENT BEFORE THE DELIMITER (#4350), so
    # `**NO NEW ASSERTIONS** — docs-only` matches exactly as `NO NEW ASSERTIONS: docs-only` does. The
    # `r` derivation below is otherwise byte-identical: `nn = _undress(l)` and `r = _undress(r)` stay,
    # because the section-4 mutant script pins them.
    if (tolower(nn) ~ /^no new assertions[*_`]*[ \t]*(:|—|–|->|=>|→|[ \t]+--?([ \t]|$))/) {
      r = nn
      if (match(tolower(r), /^no new assertions[*_`]*[ \t]*(:|—|–|->|=>|→|[ \t]+--?)/)) r = substr(r, RLENGTH + 1)
      r = _undress(r)
      # ⛔ A PLACEHOLDER IS NOT A REASON (review cycles 5-6, P2). Every carrier that TELLS a reviewer
      # about this exemption spells it `NO NEW ASSERTIONS: <why>` — the generated merge-one prompt,
      # skills/code-review/SKILL.md, and the refusal text in record-review.sh — so the literal slot is
      # the text most likely pasted, and `length()` cannot tell a slot from a reason. The quoted
      # re-spellings are a paste one keystroke away, so ONE layer of quotes comes off before the slot
      # test. STATED LIMIT, unchanged in kind: a bracketed slot or a bare `TODO` still counts as a
      # reason — this is a shape test, and every shape test has a boundary. `slot` remembers WHICH
      # refusal to give, so the message can name the cause instead of the generic column token.
      rq = r; sq = sprintf("%c", 39)
      sub(/^"/, "", rq); sub(/"$/, "", rq); sub("^" sq, "", rq); sub(sq "$", "", rq)
      # ⛔ AND THE EMPTINESS TEST READS THE STRIPPED FORM (review cycle 7, P2 — FAIL-OPEN). Testing
      # `length(r)` while testing `rq` for the slot let `NO NEW ASSERTIONS: ""` through: the reason is
      # empty once its quotes come off, but the quoted pair made it non-empty. `_undress(rq)` also
      # closes the whitespace-only case (`" "`), which is the same defect in one more spelling.
      if (length(_undress(rq)) > 0 && rq !~ /^<[^<>]*>$/) none = 1
      else if (length(_undress(rq)) > 0) slot = 1
    }
    # ⛔ A TABLE NEED NOT HAVE OUTER PIPES (#3442 review cycle 3, P2). GFM renders
    # `assertion | mutant | reddened row | observed` as a table, and refusing it told the reviewer its
    # header "must name assertion, mutant and reddened" — a column it already had. So any line carrying
    # a pipe is a table candidate; `_cells` still requires >=3 non-empty cells for a row, and the
    # header still has to name all three columns. Stated limit, unchanged in kind: this is a SHAPE
    # test, so a prose line with three pipe-separated segments can satisfy a row.
    if (l ~ /\|/) {
      k = _cells(l, C)
      if (k >= 2) {
        allsep = 1
        for (j = 1; j <= k; j++) { if (C[j] !~ /^:?-+:?$/) allsep = 0 }
        # A `|---|` RULE is never a data row, and is never a header either: on a table whose every
        # data row was deleted it would otherwise satisfy "has a row". Decided BEFORE the header
        # test so the rule can never be mistaken for one.
        if (allsep) continue
        t = tolower(l)
        # ⛔ THE HEADER RESETS `row` (#3442 review cycle 3, P1). A table ABOVE the header (a "what I
        # ran" summary is the normal shape) sets `row` while `hl` is still 0, and a later header-only
        # attribution table then inherited that row — the vacuous table, admitted. Finding the header
        # starts the attribution over: from here only a row BELOW it counts.
        # ⛔ AND THE GUARD IS `!hdr` — ONE HEADER PER SECTION (review cycle 4, P2 — FALSE BLOCK).
        # Without it, ANY row whose cells happened to say "assertion", "mutant" and "reddened"
        # RE-ENTERED the header branch and reset `row`, so an honest single-row attribution that
        # spelled the column names out in its own cells was REFUSED with a message telling the
        # reviewer to write the row it had already written. A table has one header; after it, every
        # row is data.
        # Rows count only AFTER the header — BY POSITION, NOT BY TEXT (review of #3442, P1): matching
        # the first cell against the literal `assertion` admits every DECORATED header —
        # `| assertion (file:line) | mutant | … |` — as a data row, the same vacuous table the index
        # was added to refuse.
        if (!hdr && t ~ /mutant/ && t ~ /assertion/ && t ~ /redden/) { hdr = 1; hl = i; row = 0 }
        if (k >= 3 && i > hl) row = 1
      }
    }
  }
  if (!sec) { print "MUTATION-ATTRIBUTION"; exit }
  if (none) exit
  if (!hdr) {
    # The likelier cause wins the diagnosis, because the generic token sends the reviewer to look for
    # something that is not there: an INDENTED exemption is a paste-back of the canonical block, and a
    # PLACEHOLDER one is the slot the harness itself printed. A complete table still wins over both
    # hints (this arm is reached only when !hdr).
    if (indx) { print "MUTATION-EXEMPTION-INDENTED"; exit }
    if (slot) { print "MUTATION-EXEMPTION-PLACEHOLDER"; exit }
    print "MUTATION-MUTANT-COLUMN"; exit
  }
  if (!row) print "MUTATION-ROWS"
}
'

# brief_gate_grade_role <role> — THE role a rule is evaluated with (#4152). `worker` is an alias of
# `lane`, and it is folded HERE so that no rule in this file — and none added later — can tell them
# apart. The two names exist because the callers do: `nonblocking-dispatch.sh` and `pr-doctor.py` grade
# `worker` (it is the role their generated brief is rendered for), while an author's cheap pre-flight is
# `--check <file>`, whose role defaults to `lane`. #4152 is the measurement of that pair disagreeing:
# the cheap check returned 0 on a brief the dispatcher then refused. Folding is the fix that cannot
# regress — a rule that branched on `worker` would now be unreachable rather than merely untested.
# ⛔ `fixer` AND `reviewer` ARE NOT ALIASED, because their differences are REAL (`pr-<N>` keys are a
# fixer's, the non-vacuity block is a reviewer's, and the round is a reviewer input) — those are roles
# the caller must name, and `--check` cannot invent them. See `--check`'s usage line.
brief_gate_grade_role() { # brief_gate_grade_role <role>
  case "${1:-lane}" in
    worker) printf 'lane' ;;
    *)      printf '%s' "${1:-lane}" ;;
  esac
}

# brief_gate_selfid — WHICH COPY OF THIS VALIDATOR IS EXECUTING, as `brief-gate.sh @ <digest12>`.
# ⛔ THIS EXISTS BECAUSE TWO COPIES AT TWO REVISIONS ARE INDISTINGUISHABLE FROM THE OUTSIDE (#4152's
# residual class). `nonblocking-dispatch.sh` resolves `brief-gate.sh` from FOUR homes (`$O`, `$HARNESS`,
# `$AGENT_INFRA_PATH/scripts/orchestrator-harness`, `~/.pi/agent/scripts`) — the `$O`-skew that file
# already documents — while an author runs whatever `./brief-gate.sh` their own checkout holds. So one
# brief can be measured by two validators, and until now neither said which: the author's green cheap
# check and the dispatcher's refusal were byte-indistinguishable in provenance, which is exactly the
# stale-validation-path signature a duplicated-validation defect presents ("identical but surprising").
# ⛔ A CONTENT DIGEST, NOT A GIT SHA. The copy that actually refuses a dispatch is `$O/brief-gate.sh`,
# a SEEDED FILE that is in no repository — a git sha would be unresolvable there, i.e. absent from
# exactly the case this is for. Two copies of one commit have identical bytes (one revision, correctly);
# two copies at different revisions do not, and that is the question being asked.
# ⛔ IT NEVER FAILS THE REFUSAL. With no digest tool the line reads `unresolved`, and that is deliberate:
# an identification aid that turns a readable refusal into a crash is worse than one that says nothing —
# the author is sent to re-author a brief that was already fine. Order is sha256sum → shasum → openssl,
# the portable sets on Linux and on macOS (where the fleet also runs).
brief_gate_selfid() {
  local f="${BASH_SOURCE[0]:-$0}" h=""
  if command -v sha256sum >/dev/null 2>&1; then h="$(sha256sum "$f" 2>/dev/null | cut -c1-12)"
  elif command -v shasum >/dev/null 2>&1; then h="$(shasum -a 256 "$f" 2>/dev/null | cut -c1-12)"
  elif command -v openssl >/dev/null 2>&1; then h="$(openssl dgst -sha256 "$f" 2>/dev/null | awk '{print $NF}' | cut -c1-12)"
  fi
  printf '%s @ %s' "$(basename "$f")" "${h:-unresolved}"
}

# brief_gate_record_event <outcome> <role> <brief-ref> <corr-key> <norm-flags> <missing-tokens> —
# APPEND-ONLY, BEST-EFFORT dispatch telemetry (#4350 item 5).
#
# WHY. `#4350` item 5 asks for a MEASUREMENT — refusals per 100 dispatches, and median time from the
# first refusal to the first admission — and without a durable record those are opinions. This is the
# seam that makes them a query. It records NOTHING about the brief's content: a timestamp, who called,
# the outcome, the key, the normalisation rules that fired and the tokens that refused.
#
# ⛔ IT CAN NEVER CHANGE A VERDICT. Every write is inside a subshell whose stderr and status are
# discarded, so a full disk, a permission error or a missing tool produces NO output and NO exit-code
# change. A measurement seam that can refuse a dispatch would be a new gate wearing a thermometer.
#
# ⛔ IT IS OFF BY DEFAULT OUTSIDE A REAL DISPATCH, and each off-switch exists because of a measured
# polluter, not for tidiness:
#   · `BRIEF_GATE_NO_TELEMETRY=1` — the suite's own envelope, and `worker-supply.sh` (which runs
#     `--check` on every queued order every 60 seconds: ~1,440 records/day of pure probe noise) and
#     `pr-doctor.py` (whose probe is a health check, not a dispatch);
#   · `PYTEST_CURRENT_TEST` set — any pytest suite, so a python test can never write to a live `$HOME`;
#   · no `BRIEF_GATE_CALLER` — an untagged ad-hoc CLI run (`--check` by hand) is not a dispatch;
#   · `$O/state` must ALREADY exist — the gate never creates an orchestrator state tree inside a
#     synthetic `$HOME`, which is how a hermetic test would otherwise start writing to the real one.
# ⛔ AND THE PATH IS CHECKED, NOT TRUSTED: a SYMLINK is refused (writing through one clobbers its
# target) and a non-regular file (a FIFO, a directory) is refused (a FIFO open can hang the dispatch).
# A SYMLINKED PARENT is fine when it is a directory — on macOS `/tmp` is a symlink to `private/tmp`,
# and refusing `BRIEF_GATE_TELEMETRY_LOG=/tmp/…` would make the documented override unusable.
# Every field is sanitised through `LC_ALL=C tr`, which is byte-safe on both BSD and GNU, and truncated
# so one record stays small.
brief_gate_record_event() { # brief_gate_record_event <outcome> <role> <brief-ref> <corr-key> <norm-flags> <missing>
  [ "${BRIEF_GATE_NO_TELEMETRY:-0}" = "1" ] && return 0
  [ -n "${PYTEST_CURRENT_TEST:-}" ] && return 0
  local outcome="${1:--}" role="${2:--}" bref="${3:--}" ckey="${4:--}" flags="${5:--}" mtok="${6:--}"
  local target="" base="" parent
  if [ -n "${BRIEF_GATE_TELEMETRY_LOG:-}" ]; then
    target="$BRIEF_GATE_TELEMETRY_LOG"
  elif [ -n "${BRIEF_GATE_CALLER:-}" ]; then
    base="${O:-${HOME:-}/orchestrator}"
    [ -d "$base/state" ] || return 0
    target="$base/state/brief-gate-events.tsv"
  else
    return 0
  fi
  parent="$(dirname "$target" 2>/dev/null)" || return 0
  [ -n "$parent" ] || return 0
  (
    [ -L "$target" ] && exit 0
    if [ -e "$target" ] && [ ! -f "$target" ]; then exit 0; fi
    if [ ! -d "$parent" ]; then
      [ -L "$parent" ] && exit 0
      mkdir -p "$parent" 2>/dev/null || exit 0
    fi
    _san() { printf '%s' "${1:--}" | LC_ALL=C tr '\011\015\012' '   ' | LC_ALL=C tr -d '\000-\010\013\014\016-\037' | cut -c1-240; }
    _f_o="$(_san "$outcome")"; _f_r="$(_san "$role")"; _f_c="$(_san "${BRIEF_GATE_CALLER:--}")"
    _f_k="$(_san "$ckey")"; _f_n="$(_san "$flags")"; _f_m="$(_san "$mtok")"
    # ⛔ THE CORRELATION KEY CARRIES THE INPUT IDENTITY *AND* THE ISSUE KEY, on ADMITTED *and* REFUSED
    # rows alike — that is what makes "median seconds from a refusal to the admission of the same work"
    # a query rather than an opinion (#4350 item 5). A brief with no resolvable key still correlates by
    # its own basename.
    case "$bref" in
      -|'') _f_k="stdin:${_f_k}" ;;
      *)    _f_k="file:$(basename "$bref" 2>/dev/null || printf -- '-')|${_f_k}" ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo -)" \
      "$(date -u +%s 2>/dev/null || echo 0)" \
      "$_f_c" "$_f_r" "$_f_o" "$_f_k" "$_f_n" "$_f_m" "$(brief_gate_selfid)" >> "$target"
  ) 2>/dev/null || :
  return 0
}

# brief_gate_parse_all <file> <role> <round> — the ONE shared parse for every verb that needs the shapes
# AND the cross-check (#4350). Prints the `all`-mode record stream (`N`/`W`/`C`/`OK`/tokens). Returns the
# parser's own status, so a crash is never mistaken for a clean parse.
brief_gate_parse_all() { # brief_gate_parse_all <brief-file> <role> <round>
  local f="$1" role="$2" rnd="$3" parsed="" rc=0
  parsed="$(awk -v gr_mode=all -v gr_role="$role" -v gr_round="$rnd" -v gr_cmp="$BRIEF_GATE_COMPARABLE_ROUND" "$BRIEF_GATE_PARSE_AWK" "$f")" || rc=$?
  [ -z "$parsed" ] || printf '%s\n' "$parsed"
  if [ "$role" = "reviewer" ]; then
    awk "$BRIEF_GATE_MUTATION_AWK" "$f" || rc=$?
  fi
  return "$rc"
}

# brief_gate_missing_all <file|-> [role] [round] [repo] — every missing token for a dispatch: the SHAPE
# tokens plus the PREVIOUS WORK cross-check. `--missing` is the verb an author iterates with, so it must
# see the same body `--check` sees.
# ⛔ STDIN IS MATERIALISED ONCE HERE TOO (fresh-context review of #3484, P2). Two readers over one pipe
# would leave the second at EOF, so `--missing -` reported "complete, rc=0" for a brief that `--check -`
# refuses — the diagnostic verb disagreeing with the gate is how an author is told their brief is fine
# when it is not. With ONE parser pass (#4350) the materialisation is belt-and-braces, kept because the
# cross-check still reads `refs/wip/*` from a repository and a tmpfile keeps the two readings identical.
brief_gate_missing_all() { # brief_gate_missing_all <file|-> [role] [round] [repo]
  local f="${1:--}" role="${2:-lane}" rnd repo="${4:-}" tmpf="" grade="" parsed="" miss="" pw=""
  local line body rule msg wrecs="" crecs=""
  rnd="$(brief_gate_round_norm "${3:-0}")"
  if [ "$f" = "-" ]; then
    tmpf="$(mktemp "${TMPDIR:-/tmp}/brief-gate.XXXXXX" 2>/dev/null)" || {
      # ⛔ NOT `NO-FILE` (review cycle 2, nit): the brief is right there — the TEMP FILE could not be
      # made (a full disk, an unusable TMPDIR). `NO-FILE` sends the author to look for a brief that
      # exists; this token says what actually failed, and it refuses rather than answering "complete".
      printf '[brief-gate] CANNOT VERIFY: no temp file for the stdin brief (mktemp failed) — the brief was NOT read.\n' >&2
      printf 'GATE-UNAVAILABLE\n'; return "$BRIEF_GATE_UNAVAILABLE"; }
    cat > "$tmpf"
    f="$tmpf"
  fi
  if [ ! -e "$f" ] || [ ! -r "$f" ]; then
    printf 'NO-FILE\n'; [ -n "$tmpf" ] && rm -f "$tmpf"; return 0
  fi
  if [ ! -s "$f" ]; then
    printf 'EMPTY\n'; [ -n "$tmpf" ] && rm -f "$tmpf"; return 0
  fi
  # ⛔ BOTH ARGUMENTS: #3441's review ROUND and #3484's ROLE (the WIP key rule is role-scoped), and the
  # alias is applied HERE too (#4152): the diagnostic verb an author iterates with must grade with the
  # same role the gate does, or `--missing` and `--check` disagree about one brief.
  grade="$(brief_gate_grade_role "$role")"
  parsed="$(brief_gate_parse_all "$f" "$grade" "$rnd")"
  if [ -n "$parsed" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
        OK"$_tab"*) : ;;
        N"$_tab"*) : ;;
        W"$_tab"*) wrecs="${wrecs}${wrecs:+$'\n'}$line" ;;
        C"$_tab"*) crecs="${crecs}${crecs:+$'\n'}$line" ;;
        *) miss="${miss:+$miss$'\n'}$line" ;;
      esac
    done <<< "$parsed"
  fi
  [ -z "$miss" ] || printf '%s\n' "$miss"
  if [ -n "$wrecs" ]; then
    pw="$(brief_gate_eval_wip "$repo" "$grade" "$wrecs" "$crecs")"
    if [ -n "$pw" ]; then
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
          E"$_tab"*)
            body="${line#E"$_tab"}"; msg="${body#*"$_tab"}"
            [ -z "$msg" ] || printf '%s\n' "$msg" >&2 ;;
          *) printf '%s\n' "$line" ;;
        esac
      done <<< "$pw"
    fi
  fi
  [ -n "$tmpf" ] && rm -f "$tmpf"
  return 0
}

# brief_gate_verify <brief-file|-> [role] [round] [repo] — 0 = allowed, REFUSED with the teaching message, or
# UNAVAILABLE. Prints NOTHING on stdout on success (a silent pass is a pass; the callers already log),
# and the ONE thing it may print on stderr is an AX `#10183` normalisation echo — see below.
brief_gate_verify() { # brief_gate_verify <brief-file|-> [role] [round] [repo]
  local f="${1:--}" role="${2:-lane}" rnd miss="" repo="${4:-}" tmpf="" pw="" grade="" origf=""
  local parsed="" line body kind rest rule msg wrecs="" crecs="" saw_ok=0 rc=0 flags="" outcome="" ckey=""
  local echoed=0 silent=0
  case "$role" in
    lane|fixer|reviewer|worker) : ;;
    *)
      printf '[brief-gate] CANNOT VERIFY: unknown role "%s" (expected lane|fixer|reviewer|worker).\n' \
        "$role" >&2
      printf '[brief-gate]   a cannot-verify is NEVER a pass — refusing the dispatch.\n' >&2
      return "$BRIEF_GATE_UNAVAILABLE" ;;
  esac
  rnd="$(brief_gate_round_norm "${3:-0}")"
  origf="$f"
  # stdin is INHERITED through the command substitution, so `-` reads the caller's pipe.
  if [ "$f" = "-" ]; then
    tmpf="$(mktemp "${TMPDIR:-/tmp}/brief-gate.XXXXXX" 2>/dev/null)" || {
      printf '[brief-gate] CANNOT VERIFY: no temp file for the stdin brief — refusing (a cannot-verify is never a pass).\n' >&2
      return "$BRIEF_GATE_UNAVAILABLE"; }
    cat > "$tmpf"
    f="$tmpf"
  fi
  # ⛔ THE RULES ARE EVALUATED ON THE ALIAS FORM (#4152) — `brief_gate_grade_role`. `role` stays as the
  # caller NAMED it for everything this function PRINTS, because the message must describe the dispatch
  # the caller is making. Only the verdict is computed on `grade`, where `worker` and `lane` are one
  # contract.
  grade="$(brief_gate_grade_role "$role")"
  # ⛔ NO-FILE / EMPTY ARE PRE-CHECKS, not parser output, and they SYNTHESISE the completion sentinel:
  # a missing or empty brief is a definite verdict (80), never a cannot-verify (78) — `(H56)`'s sibling
  # arms and `brief-gate.test.sh` §A both pin the difference between "the brief is deficient" and "the
  # gate could not run".
  if [ ! -e "$f" ] || [ ! -r "$f" ]; then
    parsed='NO-FILE'; saw_ok=1
  elif [ ! -s "$f" ]; then
    parsed='EMPTY'; saw_ok=1
  else
    parsed="$(brief_gate_parse_all "$f" "$grade" "$rnd")"; rc=$?
  fi
  if [ -n "$parsed" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
        OK"$_tab"*) saw_ok=1 ;;
        # ⛔ THE RECORD IS `N<TAB><silent|echo><TAB>…`, SO THE SECOND FIELD — NOT THE PRESENCE OF A TAB —
        # is what decides the channel. Testing tab-COUNT here read `silent<TAB>delim-emdash` as an ECHO
        # and printed every pure form re-spelling to stderr: a silent normalisation that shouts, which is
        # the exact opposite of the AX #10183 §1 contract (caught by §L1b).
        N"$_tab"*)
          body="${line#N"$_tab"}"
          kind="${body%%"$_tab"*}"
          rest="${body#*"$_tab"}"
          case "$kind" in
            echo)
              rule="${rest%%"$_tab"*}"; msg="${rest#*"$_tab"}"
              flags="${flags}${flags:+,}$rule"; echoed=1
              [ -z "$msg" ] || printf '%s\n' "$msg" >&2 ;;
            *)
              flags="${flags}${flags:+,}$rest"; silent=1 ;;
          esac ;;
        W"$_tab"*)
          wrecs="${wrecs}${wrecs:+$'\n'}$line"
          body="${line#W"$_tab"}"; [ -n "$ckey" ] || ckey="${body%%"$_tab"*}"
          ckey="${ckey%%,*}" ;;
        C"$_tab"*)
          crecs="${crecs}${crecs:+$'\n'}$line"
          [ -n "$ckey" ] || ckey="${line#C"$_tab"}" ;;
        *) miss="${miss:+$miss$'\n'}$line" ;;
      esac
    done <<< "$parsed"
  fi
  # ⛔ FAIL-CLOSED ON A PARSER THAT DID NOT FINISH. A non-zero awk status or a missing `OK\t1` sentinel is
  # a CANNOT-VERIFY (78), never "zero missing tokens". `saw_ok` is separate from `rc` on purpose: an awk
  # that exits 0 having printed nothing at all is the silent-loss shape, and the sentinel is what makes
  # it visible.
  if [ "$rc" -ne 0 ] || [ "$saw_ok" -ne 1 ]; then
    printf '[brief-gate] CANNOT VERIFY: the parser exited rc=%s without the completion sentinel — refusing.\n' "$rc" >&2
    brief_gate_record_event unavailable "$role" "$origf" "$ckey" "$flags" "-"
    [ -n "$tmpf" ] && rm -f "$tmpf"
    return "$BRIEF_GATE_UNAVAILABLE"
  fi
  if [ -n "$wrecs" ]; then
    pw="$(brief_gate_eval_wip "$repo" "$grade" "$wrecs" "$crecs")"
    if [ -n "$pw" ]; then
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
          # ⛔ `E<TAB>` RECORDS ARE PARTITIONED OUT OF `miss` (#4350). They are NORMALISATION, not a
          # deficiency: putting one in `miss` would refuse a brief the gate had just healed, which is
          # the exact defect AX #10183 Rule 1 names.
          E"$_tab"*)
            body="${line#E"$_tab"}"; rule="${body%%"$_tab"*}"; msg="${body#*"$_tab"}"
            flags="${flags}${flags:+,}$rule"; echoed=1
            [ -z "$msg" ] || printf '%s\n' "$msg" >&2 ;;
          *) miss="${miss:+$miss$'\n'}$line" ;;
        esac
      done <<< "$pw"
    fi
  fi
  if [ -z "$miss" ]; then
    if [ -n "$flags" ]; then
      if [ "$echoed" -eq 1 ]; then outcome=normalized_echoed; else outcome=normalized_silent; fi
    else
      outcome=admitted
    fi
    brief_gate_record_event "$outcome" "$role" "$origf" "$ckey" "$flags" "-"
    [ -n "$tmpf" ] && rm -f "$tmpf"
    return 0
  fi
  brief_gate_record_event refused "$role" "$origf" "$ckey" "$flags" "$(printf '%s' "$miss" | tr '\n' ',')"
  # ── THE REFUSAL MUST TEACH (delivery D) ───────────────────────────────────────────────────────
  # One line per item that is actually missing, in the order the author has to add them, then the
  # canonical block to paste. A refusal that only says "no research section" is a wall: the next
  # author still has to guess the shape, and guessing is how the field came to be skipped.
  local nl=$'\n' lines="" tok body=""
  while IFS= read -r tok; do
    # ⛔ THE CONTRADICTION TOKEN CARRIES ITS EVIDENCE (`TOKEN<TAB>ref,ref`), because a refusal that says
    # "a matching ref exists" while naming none sends the author to grep for the thing that refused
    # them. The token is split OFF before the case, and the evidence is printed on its own line.
    local pwev=""
    case "$tok" in PREVIOUS-WORK-WIP-CONTRADICTED*)
      pwev="${tok#PREVIOUS-WORK-WIP-CONTRADICTED}"; pwev="${pwev#$'\t'}"; tok=PREVIOUS-WORK-WIP-CONTRADICTED ;;
    esac
    case "$tok" in
      NO-FILE)   lines="${lines}  • the brief file does not exist or is not readable — a dispatch with no brief carries no contract${nl}" ;;
      EMPTY)     lines="${lines}  • the brief is EMPTY — there is nothing to research and nothing to do${nl}" ;;
      RESEARCH-SECTION)
                 lines="${lines}  • a \`## RESEARCH FIRST\` heading, containing INTERNAL:, EXTERNAL: and RUNG:${nl}" ;;
      INTERNAL)  lines="${lines}  • \`INTERNAL:\` — what this repo and its tracker ALREADY hold (issue + comments, prior attempts, open PRs, the doc for the seam)${nl}" ;;
      EXTERNAL)  lines="${lines}  • \`EXTERNAL:\` — what you will look up OUTSIDE it, and what you took from it${nl}" ;;
      RUNG)      lines="${lines}  • \`RUNG: <1|2|3> — <tool>\` — which rung of the research ladder, naming the tool (one of: ${BRIEF_GATE_TOOLS})${nl}" ;;
      CONTRADICTION-TEST)
                 lines="${lines}  • \`CONTRADICTION TEST:\` — verify the Tortoise selection and rationale, or distinguish no match from unavailable${nl}" ;;
      PREVIOUS-WORK-SECTION)
                 lines="${lines}  • a \`## PREVIOUS WORK\` heading, containing CLAIM:, WIP:, BRANCH:, WORKTREE: and PRIOR: (#3484)${nl}" ;;
      PREVIOUS-WORK-CLAIM)
                 lines="${lines}  • \`CLAIM:\` — the claim that owns this key right now (\`refs/claims/issue-<N> -> <holder>:<pid>, lease_until <ts>\`) or \`unclaimed\`${nl}" ;;
      PREVIOUS-WORK-WIP)
                 lines="${lines}  • \`WIP:\` — include the key (\`issue-<N>\`, or \`pr-<N>\` for a fixer/reviewer) in the value: \`issue-<N> -> refs/wip/<ref> @ <sha12>\`, or \`issue-<N> -> none (measured: <cmd> at <ts>)\`, or \`keyless — <why>\` for a dispatch with no issue/PR key. If \`CLAIM:\`/\`BRANCH:\`/\`WORKTREE:\` name exactly ONE unambiguous key the gate infers it, and a bare \`#<N>\` in the value counts too — zero or conflicting keys are refused. The key is what makes your absence claim CHECKABLE — this gate refuses it when \`refs/wip/*\` holds a matching ref${nl}" ;;
      PREVIOUS-WORK-WIP-CONTRADICTED)
                 lines="${lines}  • …and it CONTRADICTS \`refs/wip/*\`, which holds a rescued snapshot for the issue your WIP line is keyed to: ${pwev}${nl}  •   read it (fetch that ref locally and inspect the files it carries) and either CONTINUE that work or say why it is superseded — do not re-derive it${nl}" ;;
      PREVIOUS-WORK-BRANCH)
                 lines="${lines}  • \`BRANCH:\` — an existing \`fix/<N>\`/\`rescue/<N>\` for this key (head, commits ahead, reviewed?) or \`none\`${nl}" ;;
      PREVIOUS-WORK-WORKTREE)
                 lines="${lines}  • \`WORKTREE:\` — a worktree already on this key (path, and clean/<N> dirty files) or \`none\` — a dirty one may be your predecessor's finished work${nl}" ;;
      PREVIOUS-WORK-PRIOR)
                 lines="${lines}  • \`PRIOR:\` — what the previous attempt concluded and why it stopped, or \`no previous attempt\`${nl}" ;;
      MUTATION-ATTRIBUTION)
                 lines="${lines}  • a \`## MUTATION ATTRIBUTION\` section — per NEW assertion, the mutant that reverts the fix and the row it turns RED; or \`NO NEW ASSERTIONS: <why>\` when the diff adds none (#3442)${nl}" ;;
      MUTATION-EXEMPTION-INDENTED)
                 lines="${lines}  • …and a \`NO NEW ASSERTIONS:\` line INDENTED by 4+ spaces (or by a TAB, which is four columns) is a QUOTED CODE BLOCK, not a claim — write it at COLUMN 0. (The canonical block shows the shape indented precisely so that pasting the block cannot exempt you.)${nl}" ;;
      MUTATION-EXEMPTION-PLACEHOLDER)
                 lines="${lines}  • …and \`NO NEW ASSERTIONS: <why>\` with the slot still in it is not a reason — replace it with why THIS diff adds no assertion${nl}" ;;
      MUTATION-MUTANT-COLUMN)
                 lines="${lines}  • …its table header must name \`assertion\`, \`mutant\` and \`reddened\` — a table of prose is not an attribution${nl}" ;;
      MUTATION-ROWS)
                 lines="${lines}  • …and it needs at least ONE data row (\`| <assertion> | <mutant> | <reddened row> | <observed> |\`), or a \`NO NEW ASSERTIONS: <why>\` line${nl}" ;;
      EXTERNAL-COMPARABLES)
                 lines="${lines}  • this is review ROUND ${rnd} (>= ${BRIEF_GATE_COMPARABLE_ROUND}), so the brief must carry a \`COMPARABLES:\` line naming at least one COMPARABLE / COMPETITOR implementation and how it solves the mechanism under review (#3441). Past round 3 the loop stopped converging on 'is this line correct', so the question changes to 'what does the field do', and a local read cannot answer it. ⛔ The line is EMITTED by \`brief-gate.sh --section reviewer <round>\` — a brief that lacks it was generated without the round, which is the defect${nl}" ;;
    esac
  done <<< "$miss"

  {
    printf '[brief-gate] REFUSED — this dispatch does not carry its full contract (research + non-vacuity + round). NOTHING WAS STARTED: no model call, no session, no claim.\n'
    printf '[brief-gate]   brief: %s   role: %s   round: %s\n' "$f" "$role" "${rnd:-0}"
    # ⛔ THE VALIDATOR NAMES ITSELF (#4152 residual). A refusal is only actionable if the author can
    # tell WHICH copy refused: this box resolves the gate from four homes, so the cheap check they ran
    # and the one that judged the dispatch can be two different revisions. With the digest here, two
    # copies that disagree are two distinguishable lines instead of one repeated surprise — and the
    # dispatcher's own naming line (its resolved PATH) plus this digest identifies the pair.
    printf '[brief-gate]   validator: %s\n' "$(brief_gate_selfid)"
    printf '[brief-gate] missing:\n%s' "$lines"
    printf '[brief-gate] add exactly this to the brief, fill the <…> slots, and re-dispatch\n'
    printf '[brief-gate] (the canonical block, byte-identical to `brief-gate.sh --section %s %s`):\n' "$role" "${rnd:-0}"
    body="$(brief_gate_section "$role" "$rnd")"
    printf '%s\n' "$body" | sed 's/^/[brief-gate]   /'
    printf '[brief-gate] why: two lanes in one day acted on a false premise because their brief never forced the pass — one re-derived a root the tracker already held, one opened a duplicate PR. Both were brief defects, not lane defects (agent-infra#2258).\n'
    printf '[brief-gate] the pass is checked for PRESENCE and SHAPE only — a green run is not evidence the research was good; you still review the substance.\n'
  } >&2
  [ -n "$tmpf" ] && rm -f "$tmpf"
  return "$BRIEF_GATE_REFUSED"
}

# brief_gate_section [role] — the canonical brief block, the ONE source of this text. Every generated
# brief splices it (`lane.sh`, `fix-one.sh`, `merge-one.sh`, `pr-doctor.py`) and every authored brief
# copies it from `templates/LANE-BRIEF.md`; `brief-gate.test.sh` asserts that the canonical block passes
# this validator, so the gate cannot drift into refusing its own advice.
# ⛔ `brief-gate.test.sh` DOES NOT ASSERT THAT THE COPIES MATCH THIS OUTPUT (#4336 Part A, row 3). That
# suite's only template arms are a `--check` COMPLIANCE assertion and a label grep, so a rewording of
# either side reddens nothing THERE. ⛔ THE COPIES ARE GUARDED NOW, JUST NOT BY IT — since #4382
# `scripts/orchestrator-harness/research-first-parity.test.sh` compares, byte for byte, BOTH copies that
# carry this text: `templates/LANE-BRIEF.md` (its §1b, against this function's `--section lane` render)
# and `skills/issue-creation/SKILL.md` (its §1, against the render's RESEARCH FIRST section). The
# issue-template copy sits under a named marker with an "edit THERE, not here" line — the shape
# `reviewer-preflight.test.sh` §F.3 / §G.3 already uses for the `landing-artifacts` and
# `delivery-contract` blocks of `templates/LANE-BRIEF.md`. ⛔ `templates/LANE-BRIEF.md`'s research block
# has NO end marker (it runs straight into its `## PREVIOUS WORK` heading), so the suite pins that one by a
# heading boundary and says so in-band; do not "fix" it by inventing a marker that the template's own
# copy does not have.
# ⛔ SO: DO NOT ADD A SECOND PIN HERE, and do not re-add the claim that `brief-gate.test.sh` "asserts the
# two agree" — that claim was false, and a new check in this file beside the existing one is the
# anti-ratchet #4336 refuses. One home for the TEXT (this function); one suite for the EQUALITY
# (`research-first-parity.test.sh`).
brief_gate_section() { # brief_gate_section [role] [round]
  local role="${1:-lane}" rnd internal round_note=""
  rnd="$(brief_gate_round_norm "${2:-0}")"
  case "$role" in
    lane|worker)
      internal='read what this repo and its tracker ALREADY hold, before you decide anything: the issue AND every comment (root-cause corrections live there), `git log --all --grep` for a prior attempt, the open PRs touching the same files, the architecture doc for the seam you are about to change. Quote file:line, issue and PR numbers. If the work is ALREADY DONE, settled by a verified Tortoise decision, or already decomposed into other issues, STOP and report that with evidence instead of re-deriving it.' ;;
    fixer)
      internal='read the reviewer'"'"'s findings IN FULL, the pre-fix code at each stated location, and the earlier fix attempts on this PR (its commits and earlier review comments). Quote file:line. If a finding is already fixed at the head, say so with the commit instead of fixing it twice.' ;;
    reviewer)
      internal='read the diff IN FULL at the PR head (`git show origin/<branch>:<path>`), the linked issue and its comments, the earlier review comments on this PR, and the tracker'"'"'s record of this defect. Quote file:line. If the issue is already fixed elsewhere, that is the finding — do not review a stale premise.' ;;
    *)
      printf 'brief-gate.sh: unknown role "%s" (expected lane|fixer|reviewer|worker)\n' "$role" >&2
      return "$BRIEF_GATE_UNAVAILABLE" ;;
  esac
  # ⛔ ROUND >= 4 PUTS A LABELLED `COMPARABLES:` LINE IN THE CANONICAL BLOCK ITSELF (#3441), so the
  # brief a dispatch actually splices carries the mandate instead of relying on an author to remember
  # it — AND so the label is the thing the validator checks. Round<4 emits NO such label, which is what
  # makes `--check <round-3 brief> reviewer 7` refuse: a brief built without the round is refused by
  # the round it will be used at, which is the plumbing defect #3441 names.
  if [ "$role" = "reviewer" ] && [ "$rnd" -ge "$BRIEF_GATE_COMPARABLE_ROUND" ]; then
    round_note="COMPARABLES: name at least one COMPARABLE / COMPETITOR implementation — an agent harness, a CI
    gate, an attestation or review-budget system — and say concretely how it solves the mechanism
    under review. MANDATORY at review round ${rnd} (#3441): rounds 1-3 converge on \"is this line
    correct\"; past round 3 the loop has stopped converging, and the recurring cause is re-deriving a
    decision the field already settled. If a convergent external practice contradicts a RECORDED
    DECISION, that is a REOPEN (argue it in the decision's own home), never a quiet adoption.
"
  fi
  cat <<BRIEF
## RESEARCH FIRST — before you decide anything (agent-infra#2258)

⛔ This is not a formality and it is not deep research. Do this pass BEFORE you write code, file an
issue, or open a PR, and state its outcome in your final message. It exists because two lanes in one
day acted on a false premise: one re-derived a root the tracker already held, one opened a duplicate
PR. Both were brief defects — the lane was never asked to look first.

INTERNAL: ${internal}
EXTERNAL: look OUTSIDE this repo for how comparable systems solve this — vendor docs, specs, the
    \`research\` skill (state the rung in the RUNG line below). Say what you looked up and what you
    took from it. Skipping the rung is not allowed; \`web_fetch\` on a primary source always exists.
${round_note}RUNG: 2 — web_search model="sonar"   ⛔ REPLACE with the rung you will actually use, naming the tool:
    1 = perplexity MCP (\`mcp__seo-intelligence__perplexity_search\`) · 2 = \`web_search\` with the model
    passed explicitly (\`sonar\`) · 3 = \`web_fetch\`. If the rung you wanted does
    not load, name the rung you took AND the error you saw — a silent fallback erases the config gap.
CONTRADICTION TEST: Verify prior decisions inside Tortoise. Issues, plans, PRs, chat, code and
    vendor practice are search leads only. Cite the current decision, selected outcome and linked
    rationale. Check supersession, changed assumptions and opposing evidence before relying on it.
    IDs alone and open or unselected records cannot bind. Distinguish no applicable match from an
    unavailable lookup. Reopen conflicts with evidence. Preserve current instructions and safety gates.

## PREVIOUS WORK — did someone already start this? (agent-infra#3484)

A released claim reads as "nothing happened here" unless someone looks, and 222 rescued \`refs/wip/*\`
snapshots existed on this repo that nothing told the next actor about. Measure the five facts below
and paste the MEASUREMENT — this is the handover the reaper cannot write for you, because only you
know what the previous attempt concluded.

⛔ \`WIP:\` MUST START WITH THE KEY (\`issue-<N>\`, or \`pr-<N>\` for a fixer's PR key). That is what
makes the absence claim checkable instead of unfalsifiable: a \`WIP:\` value that names no
\`refs/wip/…\` ref is read as "there is none", and the dispatch is REFUSED when \`refs/wip/*\` holds
a snapshot for that issue. Silence is not freedom.

CLAIM:     refs/claims/issue-<N> -> <holder>:<pid>, lease_until <ts>   ·   or "unclaimed"
WIP:       issue-<N> -> refs/wip/<ref> @ <sha12>   ·   or   issue-<N> -> none (measured: <cmd> at <ts>)
           ·   or   keyless — <why this dispatch has no issue/PR key>
BRANCH:    fix/<N> / rescue/<N> -> <head>, <N> commits ahead, reviewed | unreviewed   ·   or "none"
WORKTREE:  <path> -> clean | <N> dirty files   ·   or "none"
PRIOR:     what the previous attempt concluded, and why it stopped   ·   or "no previous attempt"

Commands that answer it: \`git ls-remote origin 'refs/claims/*' 'refs/wip/*'\`,
\`git ls-remote --heads origin 'fix/<N>*' 'rescue/<N>*'\`, \`git worktree list\`, and
\`bash scripts/orchestrator-harness/brief-gate.sh --wip-refs <N>\` (the typed form of the WIP line).
BRIEF
  # ⛔ THE NON-VACUITY CONTRACT IS FOR THE REVIEWER ROLE ONLY (#3442), and the canonical block is a
  # WORKED EXAMPLE, not a template: its table is filled in, so a reviewer sees the shape it must
  # produce rather than a `<slot>` it can leave as written. `fixtures/mutation-attribution/` carries
  # the same shape for the two suite classes the issue measured (a bash suite and a python mutation
  # harness) so the copyable form exists where a suite's own author will look for it.
  # ⛔ THE SEVERITY RUBRIC COMES BEFORE THE NON-VACUITY BLOCK (#4384). `## MUTATION ATTRIBUTION` must
  # stay the LAST section of the reviewer render (`brief-gate.test.sh` truncates from its heading to
  # prove a brief complete in every other respect), so the rubric is spliced immediately before it.
  if [ "$role" = "reviewer" ]; then
    brief_gate_review_rubric_section
    brief_gate_mutation_section
  fi
  # ⛔ THE TEST-SCOPE COUNTERWEIGHT IS FOR THE FIXER ROLE ONLY (#4309), and for the same reason the
  # mutation block is reviewer-only: this block authorises CORRECTING OR DELETING a test, which is a
  # licence a lane opening new work and a reviewer grading a diff must not be handed ("delete the test"
  # would become the default answer to any red — the opposite defect). A FIXER is the one actor whose
  # brief otherwise says only "make it green", which is the asymmetry this closes.
  if [ "$role" = "fixer" ]; then
    brief_gate_test_scope_section
    brief_gate_annotation_fix_section
  fi
}

# brief_gate_test_scope_section — the canonical TEST SCOPE block (#4309). ONE home: `--section fixer`
# prints it, so the generated fixer brief cannot miss it — `fix-one.sh` splices `--section fixer` as its
# research contract, and `pr-sickness.sh` PROBES that same section (`--section fixer`, output discarded)
# before it spends a fixer, so the contract it proves present on the box is the one the fixer receives.
# A second copy in `fix-one.sh`'s heredoc would be the drift the single-source rule refuses.
#
# WHY IT EXISTS (owner ruling, 2026-12-03, and the measurement behind it). The fixer brief ordered
# "add/adjust tests so they genuinely FAIL on the pre-fix code" and carried NOTHING authorising the
# opposite move, so a lane facing a red had exactly one direction available: make the suite bigger.
# Measured on 44a07e526: `bloat|over-specific|product output|test bureaucracy` → 0 matches across 190
# harness scripts. That is bureaucratic multiplication by construction, not by accident: the brief is
# the whole of what an auto-dispatched fixer knows, so a one-sided brief is a one-directional policy.
#
# ⛔ IT DOES NOT WEAKEN A GATE. Nothing here is validated (`--check fixer` requires the RESEARCH and
# PREVIOUS WORK contracts only) and no required check, branch protection or rail rule changes. It is
# brief text: it tells the fixer what a legitimate fix is, and keeps the prohibition against silent
# weakening, so the new licence is a STATED, reasoned correction — never a quiet deletion.
#
# ⛔ AND WITHIN THE TEXT, NO CLAIM ABOUT WHERE SOMETHING ELSE LIVES (review rounds 2 and 3, both P2).
# Two iterations of the opening sentence were false in one of the two shapes this text ships in:
#   "The requirements ABOVE include …"  — false in the generated brief (the block is spliced near
#                                        the top and the requirements are listed well BELOW it);
#   "The fixer requirements IN THIS BRIEF include …" — false in the standalone `--section fixer`
#                                         render, which carries no requirements section at all
#                                         (only `## RESEARCH FIRST`, `## PREVIOUS WORK`, `## TEST SCOPE`).
# So it is now a fact about the ROLE, not a reference into the artifact: "A fixer must make tests FAIL on
# the pre-fix code." That is true in both shapes. (The reverse pointer is fine and stays: `fix-one.sh`'s
# bullet says "READ THE TEST SCOPE BLOCK ABOVE FIRST" and the block really is above that bullet.)
brief_gate_test_scope_section() {
  cat <<'TSBRIEF'

## TEST SCOPE — a failing test is not proof the code is wrong (agent-infra#4309)

A fixer must make tests FAIL on the pre-fix code. This is the counterweight, because without one a lane
facing a red has only ONE direction available: make the suite bigger, and nothing ever asks whether the
test was defending the product or merely pinning the implementation.

Decide FIRST what the failing test defends — before you touch the code or the test:

- **Product output / behaviour** — a result, a refusal, an emitted artifact, a stored state: something
  the product PROMISES to a caller. A red here is the code's fault. Fix the code.
- **An incidental shape** — a count ("exactly 7 rows"), a line offset or position, an internal name or
  call order, one letter of a lexicon, the word order of a help string, a fixture's exact byte size,
  an exact log line. A red here is usually the TEST's fault: it pinned the implementation, not the
  product. **Correcting or deleting such a test is a VALID fix** — often the right one. State the
  behaviour that is actually being defended, and why the assertion you removed pinned a shape nobody
  promised.

⛔ THE FAILURE MODE THIS FORBIDS, BY NAME: **making the suite bigger to make a red go away** — adding an
assertion, a fixture, an expected literal or a whole new test that "captures" whatever the code now
does, so the red turns green and the suite starts defending the accident too. If your fix grows the
suite and you cannot say which product behaviour the new assertions defend, it is the wrong fix — say
so in your final message rather than shipping the growth.

⛔ THE PROHIBITION STANDS: **never weaken or delete an assertion SILENTLY.** A correction or a
deletion is authorised only when it is STATED — the behaviour defended, the incidental shape that was
being pinned, and why the two are not the same thing. A quiet deletion that makes a red vanish without
anyone learning what stopped being defended is a gate bypass, not a fix.

THE ONE NARROW EXCEPTION: a test defending an anchor named in this repo's `docs/ONTOLOGY.md` or
`docs/architecture/STORAGE-ARCHITECTURE.md` is NOT deletable — those anchors are product promises, and
they are the exception precisely because they are kept few and well designed on purpose rather than
proliferated. You may still correct an incidental shape around such an anchor; you may not remove the
anchor it defends. Where the repo has neither document, there is no exception to invoke: say which doc
you looked for.
TSBRIEF
}

# brief_gate_review_rubric_section — the canonical SEVERITY RUBRIC (#4384). ONE home: `--section
# reviewer` prints it and `scripts/review-pr.sh` splices the same render, so the reviewer's brief and
# the paid reviewer's prompt cannot disagree about what blocks a merge.
#
# WHY IT EXISTS. `P0/P1/P2` blocking and `P3` non-blocking were declared in both prompts but defined
# nowhere, so a reviewer graded an internal code comment `P2` to signal diligence and the loop
# re-reviewed prose for six more cycles (`#4363` rounds 5-7; `tortoise#15681` 10 of 13 commits;
# `tortoise#15713` an `ISSUES (2)` whose findings were both in a commit MESSAGE). The rule below is
# the boundary the owner ruling of 2026-12-09 draws, and the `OVERRIDES:` it carries answers `#1537`.
brief_gate_review_rubric_section() {
  cat <<'RUBBRIEF'

## SEVERITY RUBRIC — code/contract vs internal annotation (agent-infra#4384)

Grade every finding by whether it BLOCKS the merge, and use this table for the grade. It is the
boundary, so a finding's rank is not a matter of taste and "P2 to be safe" is a defect: a P3 reported
as P2 buys a fixer round and a fresh review, which is the cost this exists to remove.

**Blocking — `P0` / `P1` / `P2`:**
- an executable bug, a fail-open path, a security hole, or a data-loss path;
- a VACUOUS test (it would pass on the pre-fix code — prove it), or a test that silently stops
  defending the behaviour it names;
- a broken public API/CLI contract, a broken MCP/SDK surface, or a broken gate;
- an UNDELIVERED functional deliverable — the change claims behaviour the diff does not implement;
- a WRONG INSTRUCTION in an executable or protocol document: `AGENTS.md`, `templates/**`,
  `skills/**`, `.github/**`, `.husky/**`, `enforcement/**`, `docs/ops/**`, `MEMORY.md`, `VENDOR.md`,
  `config/surface-manifest.yml`, `config/ci-surfaces.yml` — or in an operator runbook command.

**Non-blocking — `P3`, and NEVER upgraded to make a verdict look thorough:**
- an internal code or test COMMENT whose prose is imprecise, stale, verbose, or restates a count;
- a non-contract docstring, and inline review-cycle provenance left in a source file;
- a commit-MESSAGE wording nit, and PR-body phrasing or count wording.

With ZERO `P0`-`P2` findings the verdict is `CLEAN`, and the `P3` items are reported under
`### Non-blocking notes (P3)` — not as `ISSUES`, and not as a reason to ask for another commit. A
`P0`-`P2` finding is NEVER downgraded to ride in under `CLEAN`. **Delete over patch:** when an internal
annotation is wrong, the remedy is to DELETE the wrong sentence, never to append a correction — a
correction essay manufactures the surface the next round reviews.

> **OVERRIDES:** `#1537`'s rule that an inaccurate code comment may block once it names a wrong
> outcome — narrowed by the 2026-12-09 owner ruling (*"after two cycles of review, the code itself was
> good, and then it ended up doing six more cycles reviewing the annotations about the code"*):
> internal annotation precision is `P3` by default, while executable/protocol documents and public
> contracts keep their full blocking force.
RUBBRIEF
}

# brief_gate_annotation_fix_section — the fixer-side ANNOTATION FINDINGS block (#4384). ONE home:
# `--section fixer` prints it after the TEST SCOPE block, so the fixer brief cannot tell a fixer to
# action a prose nit the reviewer already graded `P3`.
#
# ⛔ IT MAKES NO POSITIONAL CLAIM. Two earlier spellings of the TEST SCOPE block were false in one of
# the two shapes this text ships in (spliced near the top of a generated brief vs rendered standalone),
# and `brief-gate.test.sh` pins the absence of both. So this block states facts about the ROLE, never a
# pointer into the surrounding document.
brief_gate_annotation_fix_section() {
  cat <<'ANNBRIEF'

## ANNOTATION FINDINGS — fix blockers; delete stale prose instead of growing it (agent-infra#4384)

A fixer acts on BLOCKING findings (`P0`-`P2`) and on nothing else. A `P3` note is RECORDED in the
final message and left alone: pushing a commit only for a `P3` annotation nit advances the head,
invalidates the attestation, and hands the next round a fresh diff to review — which is how one
imprecise comment became six review cycles (`#4363` rounds 5-7).

When a BLOCKING finding traces to an internal comment, docstring or review-history annotation, the fix
is DELETION: remove the inaccurate sentence or block. Do not append a correction essay, do not restate
a count, and do not add a `round N` / `P3` provenance line to the source — each of those is new prose
the next reviewer has to fact-check, and a long comment that goes stale is worse than a short one
because it still reads as authority.

A comment is not a contract. An instruction that a machine or an operator FOLLOWS is, and a wrong one
in `AGENTS.md`, `templates/**`, `skills/**`, `.github/**`, `.husky/**`, `enforcement/**`, `docs/ops/**`,
`MEMORY.md`, `VENDOR.md`, `config/surface-manifest.yml`, `config/ci-surfaces.yml`, or in a runbook
command remains a BLOCKING finding — executable words are not prose.
ANNBRIEF
}

# brief_gate_mutation_section — the canonical NON-VACUITY block (#3442). ONE home: the reviewer's
# brief splices it, `record-review.sh`'s refusal points at it, and `--section reviewer` prints it, so
# the shape the gate teaches and the shape the recorder demands cannot diverge.
brief_gate_mutation_section() {
  cat <<'MUTBRIEF'

## MUTATION ATTRIBUTION — every NEW assertion names the mutant that reddens it (agent-infra#3442)

A clean verdict is a claim that the new guards CAN FAIL — and until #3442 nothing on the path asked
anyone to show it. Five PRs in one night were reviewed clean over assertions that would have stayed
GREEN with the bug restored; the mutation leg was simply ABSENT, and absence is invisible to every
other review check. Do this pass LAST, immediately before you return a clean verdict.

For EVERY assertion the diff ADDS OR CHANGES that claims to protect a behaviour, state the edit that
reverts that behaviour and the row that goes RED. Rows are one line each:

| assertion | mutant (the edit that reverts the fix) | reddened row | observed |
|---|---|---|---|
| `scripts/x.sh:120` — "the gate refuses an empty brief" | `sed 's/rc=80/rc=0/' scripts/x.sh` | `x.test.sh` §A (i) | `❌ … REFUSED with 80 (got 0)`, rc=1 |

If the diff adds no assertion at all, say so instead of leaving the table out — one labelled line.
Its shape is shown as an INDENTED code block on purpose: a LIVE `NO NEW ASSERTIONS:` line inside this
block would exempt EVERY artifact pasted from it — including one whose table was deleted — which is
the fabricate-by-paste-back this contract exists to refuse. Type the line yourself:

    NO NEW ASSERTIONS: docs-only — the diff touches `docs/ops/*.md` and no executable assertion.

⛔ Write that line at COLUMN 0. The indented form above is a QUOTED code block and the parser skips
it — which is why it is shown that way (a LIVE line in this block would exempt every verdict pasted
from it, including one whose table was deleted). A verdict refused for indenting it is told so by
name.

⛔ THREE RULES, and rule 3 is a FINDING, never a nit:
1. A mutant per NEW GUARD — not per file, not per PR. An assertion that encodes a fix gets its own row.
2. The catch must be ATTRIBUTABLE. A mutant that reddens the suite through an UNRELATED row is not a
   proof: name the row that names the behaviour (measured: #3355's first review found a mutation that
   anchored the repair-arm `continue` instead of the liveness leg it was supposed to protect).
3. An assertion whose value cannot vary under ANY mutation of the diff is dead weight that actively
   misleads the next reader into thinking the guard is covered. Make it reachable or delete it. A
   comment explaining why it cannot fail is NOT a fix.

⛔ "I read the diff and it looks right" is not this pass, and a suite that passes on the pre-fix code
is not evidence the fix is tested. A verdict with no attribution block is INCOMPLETE, not clean: the
recorder refuses to mint `clean` over it (`record-review.sh`, exit 3).
MUTBRIEF
}

# brief_gate_line [role] — ONE line for the lane log, so the mandate is visible in what an operator
# greps, exactly like `reviewer_preflight_line` (#2148). The long form is in the brief.
brief_gate_line() { # brief_gate_line [role]
  local role="${1:-lane}"
  if [ "$role" = "reviewer" ]; then
    printf '[gate] #2258 research-first: this brief carries a RESEARCH FIRST section (INTERNAL + EXTERNAL + RUNG/tool) and a CONTRADICTION TEST line. Do the pass BEFORE deciding anything; if the work is already done or already decided, report that with evidence instead of re-deriving it. The dispatch is REFUSED without both (brief-gate.sh, exit 80). [gate] #3484 previous work: a PREVIOUS WORK block (CLAIM / WIP / BRANCH / WORKTREE / PRIOR) is required too, WIP keyed `issue-<N>` — a WIP line that names no ref is REFUSED when refs/wip/* holds a snapshot for that issue. [gate] #3442 non-vacuity: a CLEAN verdict must also carry a MUTATION ATTRIBUTION block — per new assertion, the mutant that reverts it and the row that goes RED (or `NO NEW ASSERTIONS: <why>`). A verdict without it is INCOMPLETE, not clean, and record-review.sh refuses to mint `clean` over it.'
    return 0
  fi
  printf '[gate] #2258 research-first: this brief carries a RESEARCH FIRST section (INTERNAL + EXTERNAL + RUNG/tool) and a CONTRADICTION TEST line. Do the pass BEFORE deciding anything; if the work is already done or already decided, report that with evidence instead of re-deriving it. The dispatch is REFUSED without both (brief-gate.sh, exit 80). [gate] #3484 previous work: the same refusal applies without a PREVIOUS WORK block (CLAIM / WIP / BRANCH / WORKTREE / PRIOR), WIP keyed `issue-<N>`; a WIP line that names no ref is refused when refs/wip/* holds a snapshot for that issue.'
}

# ── CLI: for callers, for tests, and for a human who wants the exact text ────────────────────────
#   bash brief-gate.sh --check <file|-> [role] [round] [repo]  → 0 pass · 80 refused (message on stderr) · 78 cannot verify
#
# ⛔ TELEMETRY (best-effort, never a gate) — #4350 item 5 asks for a MEASUREMENT, and a measurement
# needs a record. `--check` appends ONE tab-separated row to `$O/state/brief-gate-events.tsv` when, and
# only when, a CALLER tagged the invocation; nothing else on this path can create the file.
#     BRIEF_GATE_CALLER=<name>        who dispatched (prints as `caller`; the tag is what enables a row)
#     BRIEF_GATE_NO_TELEMETRY=1       disable entirely (probes, suites, `worker-supply.sh`)
#     BRIEF_GATE_SKIP_TELEMETRY=1     per-invocation dedupe, honoured by `spawn-gate.sh::brief_gate_run`
#                                     (a caller that already recorded the dispatch); mapped to the
#                                     _NO_ form at one point and SCRUBBED at the `pi` exec boundary
#     BRIEF_GATE_TELEMETRY_LOG=<path> write somewhere else (tests, ops)
#   Schema (9 columns): `ts_iso  epoch_s  caller  role  outcome  corr_key  norm_flags  missing_tokens
#   validator_id`, where `outcome` ∈ {admitted, normalized_silent, normalized_echoed, refused,
#   unavailable} and `corr_key` is `file:<basename>|<issue-key|->` or `stdin:<issue-key|->` — carried on
#   REFUSED rows too, so "time from the first refusal to the first admission of the same work" is a
#   query and not an opinion. A symlinked or non-regular target is REFUSED (never written through), and
#   every field is `LC_ALL=C tr`-sanitised. The write is inside a subshell whose status is discarded: a
#   full disk cannot change a verdict.
#   bash brief-gate.sh --missing <file|-> [role] [round] [repo] → the missing tokens, one per line
#
# ⛔ THE CHEAP CHECK AND THE DISPATCH PATH ARE ONE VERDICT (#4152) — with two things the caller must
# supply, because they are inputs the gate cannot invent:
#   • `role`/`round`: the defaults are `lane`/`0`, which is what every AUTHORED-brief dispatch uses
#     (`nonblocking-dispatch.sh` grades `worker`, and `worker` is folded onto `lane` — see
#     `brief_gate_grade_role`). A brief destined for `fix-one.sh` or `merge-one.sh` must be checked as
#     `fixer` / `reviewer <round>`: `pr-<N>` WIP keys, the non-vacuity block and (from round 4) the
#     `COMPARABLES:` line are role- and round-scoped, so grading them as `lane` would be a different
#     question — and a 0 there is not evidence about the dispatch that will run.
#   • `repo`: the PREVIOUS WORK cross-check measures `refs/wip/*` in THIS repository (an explicit path is
#     taken strictly) and otherwise in whatever the caller's CWD resolves to (or `$CLAIM_REPO`/`$REPO`,
#     when the caller's environment sets one — that outranks the CWD). A dispatch from a different
#     checkout must name the target repo here, or the measurement is about the wrong tree.
#     `nonblocking-dispatch.sh` passes its own worktree for exactly this reason.
#     ⛔ AND THE ARGUMENT IS ONLY HALF OF IT (#4152): the cheap check is evidence about the dispatch
#     only when BOTH CALLERS ARE THE SAME FILE. `nonblocking-dispatch.sh` resolves the validator from
#     four homes while an author runs their checkout's copy, so a green `--check` can be a green about a
#     different validator. The refusal block prints the executing copy's content digest
#     (`validator: brief-gate.sh @ <digest12>`) for precisely that comparison — if the refusals from the
#     two places name different digests, the brief was not the problem, the two copies were.
#   bash brief-gate.sh --mutation-missing <file|-> → the NON-VACUITY tokens alone (the artifact verb;
#                                                   `record-review.sh` calls this on a review comment)
#   bash brief-gate.sh --wip-refs <issue> [repo]  → `<ref>\t<sha12>` per refs/wip ref belonging to the
#                                                   issue · 0 answered (empty IS an answer) · 2 unmeasured
#                                                   (the ONE ref matcher: claim-reaper.sh and claims.sh
#                                                   call this for the handover line, #3484)
#   bash brief-gate.sh --section [role] [round]  → the canonical brief block
#   bash brief-gate.sh --review-rubric-section   → the canonical SEVERITY RUBRIC block alone (#4384)
#   bash brief-gate.sh --annotation-fix-section  → the canonical ANNOTATION FINDINGS block alone (#4384)
#   bash brief-gate.sh --mutation-section        → the canonical NON-VACUITY block alone
#   bash brief-gate.sh --line [role]             → the one-line disclosure
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --check)   shift; brief_gate_verify "${1:--}" "${2:-lane}" "${3:-0}" "${4:-}" ;;
    --missing) shift; brief_gate_missing_all "${1:--}" "${2:-lane}" "${3:-0}" "${4:-}" ;;
    --wip-refs) shift; brief_gate_wip_refs "${1:-}" "${2:-}" ;;
    --mutation-missing) shift; brief_gate_mutation_missing "${1:--}" ;;
    --section) shift; brief_gate_section "${1:-lane}" "${2:-0}" ;;
    --review-rubric-section) brief_gate_review_rubric_section ;;
    --annotation-fix-section) brief_gate_annotation_fix_section ;;
    --mutation-section) brief_gate_mutation_section ;;
    --line)    shift; brief_gate_line "${1:-lane}" ;;
    *)
      printf 'usage: %s --check <brief-file|-> [lane|fixer|reviewer|worker] [round] [repo]\n' "$0" >&2
      printf '       (the [repo] argument is required for a green run to be evidence about a DISPATCH: the\n' >&2
      printf '       dispatcher measures its own worktree, so a check run from another tree measures another\n' >&2
      printf '       repository — and both callers must be the SAME brief-gate.sh file, which the refusal\n' >&2
      printf '       block names as `validator: brief-gate.sh @ <digest12>`)\n' >&2
      printf '       %s --missing <brief-file|-> [role] [round] [repo] | --mutation-missing <file|->\n' "$0" >&2
      printf '       %s --wip-refs <issue> [repo]\n' "$0" >&2
      printf '       %s --section [role] [round] | --mutation-section | --review-rubric-section\n' "$0" >&2
      printf '       %s --annotation-fix-section | --line [role]\n' "$0" >&2
      exit "$BRIEF_GATE_UNAVAILABLE" ;;
  esac
fi
