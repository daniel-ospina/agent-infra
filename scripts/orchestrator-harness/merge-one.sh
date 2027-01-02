#!/usr/bin/env bash
# merge-one.sh <repo-path> <owner/repo> <pr> <branch>
# merge-one.sh --argv <file>            (4 lines: repo, owner/repo, pr, branch)
# Full chain for ONE PR: fresh-context review -> evidence comment -> record-review -> wait green -> merge.
# This box holds the AI_REVIEW_GATE_KEY, so it owns the merge authority for its own PRs.
#
# ⛔ TERMINAL STATE (#1717). Every failure that leaves the signed marker absent — the record step
# cannot run, the reviewer posted no evidence comment, the record itself failed — writes
# `$O/state/parked-<PR>` (the head a human must look at) BEFORE exiting, instead of exiting
# silently. That file is what the controller's parked guard reads, so the loop stops instead of
# spawning another review; and this script refuses to re-review an already-parked head itself, so
# the chain-<N> and fix-one.sh paths (which never consult the controller) cannot re-pay either.
# A later push changes the head and re-arms the PR by construction.
set -u
# --argv exists because these values are attacker-influenced (a PR branch name may contain quotes,
# semicolons, $ and backticks) and the controller must launch us from a tmux `sh -c` string.
# Passing them through a file keeps every PR-derived value out of that string entirely.
if [ "${1:-}" = "--argv" ]; then
  ARGV="${2:-}"
  [ -f "$ARGV" ] || { echo "[merge] missing argv file: $ARGV" >&2; exit 1; }
  { read -r REPO; read -r OR; read -r PR; read -r BR; } < "$ARGV"
  rm -f "$ARGV"
else
  REPO="$1"; OR="$2"; PR="$3"; BR="$4"
fi
case "${PR:-}" in ''|*[!0-9]*) echo "[merge] refusing non-numeric PR: ${PR:-<empty>}" >&2; exit 1 ;; esac
# Guard-before-use for env tunables. Every OTHER limit in this file is validated before it is
# used; `REVIEW_TIMEOUT` was the lone exception and it fed ARITHMETIC (P1, 2026-10-14 adversarial
# review — see the coercion note at the claim block).
# ⛔ REJECT LEADING ZEROS (P2, second review round, 2026-10-14): the first fix used
# `''|*[!0-9]*`, which ACCEPTS `08` — so `CLAIM_LEASE=$(( 08 + 1200 ))` still reached the arithmetic.
# On /bin/bash 3.2.57 `$(( ))` parses base 0, where a leading 0 means OCTAL, and `08`/`09` are not
# octal; the failed assignment ABORTS the rest of the enclosing `if` body and resumes after `fi`
# with status 0, so claim_acquire never ran and the worker reported success. Accept only `0` or
# `[1-9][0-9]*`.
is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; 0) return 0 ;; 0*) return 1 ;; *) return 0 ;; esac; }
# ⛔ MAGNITUDE, NOT JUST SHAPE (P2, third review round, 2026-10-14). `is_num` is UNBOUNDED, so it
# accepted `9223372036854775807`; `CLAIM_LEASE=$(( REVIEW_TIMEOUT + 1200 ))` then wrapped NEGATIVE,
# `claims.sh`'s `until=$(( now + ttl ))` was negative, `_lease_of`'s anchored ASCII-digit match could not parse the minus
# sign, and an unparseable lease is never read as EXPIRED — so that PR/head was frozen across ALL
# boxes with no automatic recovery (`claim_prune` could not reap it before #3203's bounded arm). FAIL-CLOSED, the opposite of the design's
# fail-open policy. `is_limit` (is_num AND at most 9 digits) is the predicate orch-loop.sh applies to
# every other tunable for exactly this reason, and 9 digits cannot overflow the sum below.
is_limit() { is_num "${1:-}" && [ "${#1}" -le 9 ]; }
# [rrceiling:begin]
# ⛔ THE ROUND CEILING'S DECISION, IN ONE PLACE AND EXTRACTABLE (fresh review of #3441, P1).
# `orch-loop.sh` refuses and parks at `MAX_REVIEW` on its DISPATCH arm, but `merge-one.sh` is reachable
# DIRECTLY — `chain-<N>`, `fix-one.sh`, `lane-merge.sh` and a hand-run operator all invoke it — and this
# file did not read the ceiling at all, so a direct review bought round `n+1` past a budget already
# spent. The documented bound was therefore "exact for controller-dispatched reviews, delayed by at most
# one direct review" (README §4 says so in as many words) and NOTHING enforced the delay.
# It lives in this marked block rather than inline because a decision nobody can DRIVE is a decision
# nobody can pin: `pr-dispatch.test.sh` extracts this block and drives it, and mutates `-ge` to `-gt`
# and drops the `max >= 1` guard to prove the arms would red on a revert.
# ⛔ SCOPE OF THE WORD "EVERY": this closes the ceiling's coverage of BOTH HARNESS INGRESSES (the
# controller's dispatch arm and this file). It does NOT bound `scripts/review-pr.sh`, the third ingress —
# a lane-facing reviewer spawner that neither consults nor spends `reviewround-<PR>`. That gap is stated
# in README §4 and tracked as agent-infra#3494; it is not claimed closed here (round-14 review, P2).
_rr_ceiling_hit() { # <book> <max> -> 0 when the NEXT review round must be REFUSED
  # ⛔ NO `:-DEFAULT` ON EITHER PARAMETER (round-15 review, P3): `local book="${1:-0}" max="${2:-10}"`
  # looked like a second rule, but the coercions below are the ONE rule — they repair an empty or
  # garbage argument already, so the defaults were unreachable and unpinnable (a mutant changing
  # `${2:-10}` to `${2:-3}` stayed GREEN, correctly: the coercion then turns 3 into 3, not into 10). A
  # reader could not tell which spelling was load-bearing, and an edit that "simplified" the coercion
  # while trusting the default would silently become report-only for a one-argument caller.
  local book="${1:-}" max="${2:-}"
  # Coerce BOTH the way every other reader of this knob does: a non-numeric or oversized max falls back
  # to the documented default (never to 0, which would mean report-only by accident).
  max="$(_rr_coerce_max "${max:-}")"
  # An unreadable BOOK is not round zero — it is the writer's own 9-digit ceiling (see `_rr_read_book`).
  case "${book:-}" in ''|*[!0-9]*) book=999999999 ;; *) [ "${#book}" -le 9 ] || book=999999999 ;; esac
  # ⛔ 0 IS REPORT-ONLY, NOT A CEILING: `[ 0 -ge 0 ]` would refuse every round on a box whose knob says
  # "buy none", the opposite of the report-only idiom `MAX_REVIEW_TRIES=0` uses. Same rule as
  # `orch-loop.sh::review_round_exhausted`, so the two ingress points cannot disagree about WHETHER TO
  # REFUSE. ⛔ THEY DELIBERATELY DIFFER ON ONE HALF, AND `review_round_spend` CARRIES IT (fresh review of
  # #3441, P2 — this comment used to claim the ingresses "cannot disagree" at all, which was false).
  # Here the ceiling is simply DISABLED: a direct caller (`chain-<N>`, `fix-one.sh`, `lane-merge.sh`, an
  # operator) explicitly asked for this review, and inventing a refusal code for a policy knob would
  # break readers that classify 3/75/80/127. So the review IS bought — and NO ROUND IS BANKED, because a
  # box configured to buy none must not come back to a counter it filled: banking made a later restore of
  # the knob park every such PR at `rounds=<n+1>/10` with a REVIEW-CEILING reason asserting a budget
  # nobody configured (measured: book 10, MAX_REVIEW=0, exit 0, book became 11). The CONTROLLER is the
  # half that dispatches nothing at all (`orch-loop.sh::review_ceiling_report_only`).
  [ "$max" -ge 1 ] || return 1
  # `-ge`, not `-gt`: the ceiling is the number of rounds the PR may SPEND, so at book == max it is the
  # NEXT round that is refused — a guard that buys the review it exists to refuse is not a guard.
  [ "$book" -ge "$max" ]
}
# ⛔ THE `max` COERCION, AND THE REPORT-ONLY QUESTION IT ANSWERS, IN ONE PLACE EACH (fresh review of
# #3441, P2). `_rr_ceiling_hit` needs the coercion to decide WHETHER TO REFUSE; `review_round_spend`
# needs the SAME answer to decide whether this box banks rounds at all, because a report-only box must
# not come back to a counter it filled. Two copies of the rule would be two rules, and they already
# disagreed on the leading-zero spelling (`00` coerces to 0 here, and `is_limit` — which refuses a
# leading zero outright — read it as unusable): that is precisely how a report-only box ends up banking.
# `_rr_coerce_max` is the ONE reader; nothing else may re-spell `10#`.
_rr_coerce_max() { # <max> -> the documented default when unusable, else its base-10 value
  # ⛔ THE SAME RULE AS `is_limit`/`is_num`, WHICH IS WHAT THE CONTROLLER USES (fresh review of #3441,
  # P3 — MEASURED DIVERGENCE). This function used to accept a leading zero (`10#09` ⇒ 9, `10#00` ⇒ 0),
  # while `is_num` REFUSES `0*` outright, so `orch-loop.sh` normalises the same knob to the default 10:
  # `MAX_REVIEW=09` gave the controller a 10-round ceiling and this ingress a 9-round one (parking a
  # direct review two rounds early), and `MAX_REVIEW=00` gave the controller 10 rounds while this file
  # read REPORT-ONLY (`_rr_report_only 0` ⇒ no round ever banked, the budget permanently unbindable).
  # Two readers of one knob must not disagree about it any more than two readers of one book may — and
  # the file's own note claimed they "cannot disagree about WHETHER TO REFUSE", which was false on `00`.
  # `0` EXACTLY is still report-only (`is_limit 0` is true, and README §4 documents `MAX_REVIEW=0` that
  # way); every other leading-zero spelling is UNUSABLE and falls back to the documented default.
  case "${1:-}" in
    ''|*[!0-9]*) printf '10\n' ;;
    0) printf '0\n' ;;
    0*) printf '10\n' ;;
    *) if [ "${#1}" -le 9 ]; then printf '%s\n' "$(( 10#${1} ))"; else printf '10\n'; fi ;;
  esac
}
_rr_report_only() { # <max> -> 0 when MAX_REVIEW says this box buys no review rounds
  [ "$(_rr_coerce_max "${1:-}")" -lt 1 ]
}
# [rrceiling:end]
# ⛔ EXPORTED for the same reason as lane.sh: the SPAWN POINT is a child process (#1884).
KIND=reviewer; TAG="$PR"; export KIND TAG
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
O="${O:-$HOME/orchestrator}"; mkdir -p "$O/logs" "$O/state"
L="$O/logs/merge-$PR"
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
# ⛔ THE gh SHIM MUST STAY FIRST (#1988). The line above prepends the tool dirs, so a REAL gh in
# either of them outranks the seeded `$O/gh-rest` (Mac REST adapter) / `$O/gh-limit` (cell
# serialiser) — and a shim that is never resolved is an INERT layer: it reports protection and
# provides none. Re-assert both here, adapter last so `$O/gh-rest` (which itself calls the same
# helper) wins where it exists. Guarded by `-d`, so a box that ships neither is unchanged.
# ⛔ AND THE ROOTS ARE TWO NAMES NOW (#2095; review of #3846 — the same class as :46-54). `O` is the
# controller's STATE dir and `O_WORK` is the harness root, so on an `ORC_STATE_DIR`/isolated instance
# `$O/gh-limit` and `$O/gh-rest` do not exist and BOTH adapters silently vanish — an INERT layer of
# exactly the kind this block exists to prevent, on the worker that lands every PR. `_M1_MOD` is
# declared at :164, after this point, so the work root is read from `O_WORK` directly; unset, it IS
# `$O` (the pre-#2095 behaviour).
if [ -d "${O_WORK:-$O}/gh-limit" ]; then PATH="${O_WORK:-$O}/gh-limit:$PATH"; fi
if [ -d "${O_WORK:-$O}/gh-rest" ]; then PATH="${O_WORK:-$O}/gh-rest:$PATH"; fi

# ── THE LANE-REGISTRY REPO, PROPAGATED LIKE EVERY OTHER LAUNCHER (agent-infra#4368) ────────────────
# `lane_registry_begin` publishes the record into a git ref in a REPO, and on a box whose harness root
# is not a checkout that repo has to be NAMED. `lane.sh`/`fix-one.sh` learned that in #4368; this file
# `cd`s into `$REPO` and then opens a registry record, so without the same propagation its reviewer
# record was published to a repo derived from whatever checkout the cwd happened to be — or to none.
# The order is the sibling's: an explicit `LANE_REGISTRY_REPO` wins, then the controller's
# `HARNESS_REPO`, then the harness root the operator already points at.
LANE_REGISTRY_REPO="${LANE_REGISTRY_REPO:-${HARNESS_REPO:-${AGENT_INFRA_PATH:-}}}"
export LANE_REGISTRY_REPO

# ── THE ONE GATED AGENT INVOCATION (agent-infra#4416) ────────────────────────────────────────────
# This file used to carry its OWN `run_agent()`: a bare `pi -p` with a `sleep` watchdog and NO gate of
# its own anywhere — no load, no disk, no memory, no capability, no fork floor, no lane registry, no
# signal teardown, no rc=127 translation. That copy is DELETED below and the reviewer now goes through
# `spawn-gate.sh::run_agent`, which is the one implementation every other launcher already uses.
# ⛔ FAIL LOUD, NEVER DEGRADE. An unsourced helper leaves `run_agent` undefined, and an undefined
# function must never be read as "the review failed" or "the reviewer ran": the two readings a caller
# can take are a spent round and a parked PR. `exit 78` is this file's harness-fault code, and the
# `command -v` check is a SECOND question — a pre-#4416 `$O/spawn-gate.sh` sources cleanly and defines
# no `run_agent` at all, which the source status alone cannot tell (the same file-by-file `$O` seeding
# skew every other module here guards against).
# ⛔ SOURCED AFTER THE PATH EXPORT (`:123-136`), not before it: `spawn-gate.sh` derives `_NCPU` at SOURCE
# time via `sysctl`/`nproc`/`getconf`, so sourcing it under the pre-export PATH pins `_NCPU=4` and
# MAX_LOAD=40 for every cell — the #1702 failure `lane.sh` records for exactly this ordering.
. "$SELF/spawn-gate.sh" || { echo "[merge $PR] FATAL: $SELF/spawn-gate.sh missing — refusing to run an ungated reviewer" >&2; exit 78; }
command -v run_agent >/dev/null 2>&1 || { echo "[merge $PR] FATAL: $SELF/spawn-gate.sh is stale (it defines no run_agent) — refusing to run an ungated reviewer; redeploy: bash scripts/orchestrator-harness/deploy-harness.sh --repo . --o \"$O\"" >&2; exit 78; }
# ── THE GATE DECISION IS MEASURED, NOT ASSUMED (agent-infra#2319) — see lane.sh for the full note.
# ⛔ A REVIEWER STILL NEEDS THE GATES OFF? No: the reviewer is the thing that SATISFIES them. It
# commits nothing and merges through `admin-merge.sh` (a shell rail that reads the head-bound record),
# so it does not need — and must not silently inherit — a permanent bypass.
. "$SELF/gate-policy.sh" 2>/dev/null || { echo "[merge $PR] FATAL: $SELF/gate-policy.sh missing — refusing to run a lander that cannot say whether its gates are on" >&2; exit 78; }
apply_gate_policy merge-one
# ── THE MANDATORY LANE REPORT'S CONSUMER (#2977, owner ruling 2026-10-28) ─────────────────────────
# The ruling keeps push/PR authority with the session gates bypassed BY DESIGN and moves the guarantee
# to the harness: a durable per-lane report plus a verifier that refuses to merge on silence. The report
# existed and NOTHING read it (measured 2026-11-07: `rg WORKTREE-REPORT merge-one.sh` -> 0 hits) while
# the consumer repos' docs asserted the refusal existed — a doc promising a gate the code lacks is
# itself the bypass. Sourced WITHOUT `|| true`, like gate-policy.sh above: a lander that cannot load
# its evidence gate must not run pretending it has one.
LANE_REPORT_GATE="$SELF/lane-report-gate.sh"
[ -f "$LANE_REPORT_GATE" ] || LANE_REPORT_GATE="${O:-}/lane-report-gate.sh"
. "$LANE_REPORT_GATE" 2>/dev/null || { echo "[merge $PR] FATAL: lane-report-gate.sh missing (looked in $SELF and \${O:-/nonexistent}) — refusing to run a lander whose evidence gate cannot load (#2977); redeploy: bash scripts/orchestrator-harness/deploy-harness.sh --repo . --o \"$O\"" >&2; exit 78; }
# ⛔ A DIFFERENT HATCH, DELIBERATELY UNTOUCHED: main-edits is a declared escape for writing to a main
# checkout, not a review bypass, and #2319 does not rule on it.
export AGENT_ALLOW_MAIN_EDITS=1 ELDATO_ALLOW_MAIN_EDITS=1
export PI_MCP_SERVERS=none   # headless reviewer uses no MCP servers — saves ~25 processes/run
export PI_SKIP_VERSION_CHECK=1 SKILL_ENFORCER_DISABLED=1 LOOP_ENFORCER_DISABLED=1 SLACK_BRIDGE_DISABLE=1 VISION_INTERCEPTOR_DISABLED=1
cd "$REPO" || exit 1

# ── the per-repo merge contract (agent-infra#1764) ─────────────────────────────
# The SAME home orch-loop.sh uses, so the two cannot disagree about what this repo requires or
# which merge authority it has. REQ in the environment is an operator override; capture it ONCE
# (REQ is overwritten below with the resolved value).
_M1_HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
# ⛔ THE WORK ROOT, DEFINED BEFORE ANYTHING READS A SCRIPT (fresh-context review of #3846, P1). The
# controller exports `O` = its STATE dir and `O_WORK` = the harness root, and the two differ whenever a
# state dir is named (`ORC_STATE_DIR`) or a copy is isolated. Everything this file SOURCES OR EXECUTES
# lives in the work root; everything it WRITES (`logs/`, `state/`) stays on `$O`. `_M1_HERE` remains the
# last-resort home for a box whose `$O` predates a module.
_M1_MOD="${O_WORK:-$O}"
if [ -f "$_M1_MOD/repo-authority.sh" ]; then . "$_M1_MOD/repo-authority.sh"
elif [ -f "$_M1_HERE/repo-authority.sh" ]; then . "$_M1_HERE/repo-authority.sh"
else echo "[merge $PR] FATAL repo-authority.sh not found (looked in $_M1_MOD and ${_M1_HERE:-<unresolved>}) — refusing to run without the per-repo merge contract" >> "$L.log"; exit 1; fi
# ⚠️ review round 3: a PRESENT but stale/partial repo-authority.sh sources cleanly, yields
# REQ="" (read as `rail`), and the refusal below never fires — the resolver must actually exist.
# ⛔ THE NAME-SET HELPERS TOO (#4339): a rolling deploy leaves `$O` one file behind, and a pre-#4339
# copy has the resolver but not `names_render` — which this file uses to render the contract it
# merged on. A stale module is a NAMED fatal here, exactly like a missing resolver.
command -v resolve_required_checks >/dev/null 2>&1 && command -v merge_authority >/dev/null 2>&1 \
  && command -v names_render >/dev/null 2>&1 \
  || { echo "[merge $PR] FATAL repo-authority.sh is stale (no resolve_required_checks/merge_authority, or no #4339 names_render) — refusing to run without the per-repo merge contract" >> "$L.log"; exit 1; }
REQ_OVERRIDE="${REQ:-}"
REQ=""
# ── AGENT_GH_REAL: pin the ONE real gh this box resolves (agent-infra#2320) ──────────────────────
# This worker is about to make the read the whole merge contract rests on. MEASURED 2026-10-22: the
# wrapper chain resolved to ITSELF on the owner's Mac, every gh call returned EMPTY, protection read
# UNREADABLE and THIS script refused every merge (exit 5) while the reported cause pointed at
# permissions. A pin exported here — per box, DISCOVERED from PATH, never a hardcoded home — is what
# stops the chain re-forming. Best-effort: if it cannot be pinned the read below still fails closed,
# and `bin/harness status` names it. ⛔ Interface-guarded so a pre-#2320 `$O` copy is a no-op rather
# than a 127 in the merge log.
if command -v ensure_agent_gh_real >/dev/null 2>&1; then ensure_agent_gh_real || true; fi

# ── the rail-refusal RECORD (the controller's red-fixer role reads it) ──────────
# Sourced from the SAME two homes as every other shared module here (`$O` is what the daemon
# executes; the directory is the fallback for a box whose $O predates this change). NOT fatal when
# missing: this file's job is to merge, and refusing to merge because the RECORD of a refusal cannot
# be written would turn a new observability path into an outage. The refusal path says so loudly
# instead (see the [railrefusal] block) — a silent degrade is the failure mode that matters here.
if [ -f "$_M1_MOD/rail-refusal.sh" ]; then . "$_M1_MOD/rail-refusal.sh"
elif [ -f "$_M1_HERE/rail-refusal.sh" ]; then . "$_M1_HERE/rail-refusal.sh"
else echo "[merge $PR] ⚠️ rail-refusal.sh not found (looked in $_M1_MOD and ${_M1_HERE:-<unresolved>}) — a rail refusal will NOT be recorded, so no red-fixer can be spawned from it" >> "$L.log"; fi
command -v rail_refusal_record >/dev/null 2>&1 || echo "[merge $PR] ⚠️ rail-refusal.sh is stale/partial (no rail_refusal_record) — a rail refusal will NOT be recorded" >> "$L.log"

# ── the RESEARCH contract for the reviewer's brief (#2258) ───────────────────────────────────────
# `brief_gate_sh` is resolved ONCE here and used TWICE: the `--section` call that builds the brief
# below, and the `--check` call inside `spawn-gate.sh::run_agent` (which resolves its own copy through
# `brief_gate_lib`; the two searches list the same homes in the same order). ⛔ THE MANDATE-FILE COPY
# THIS BLOCK USED TO CARRY IS GONE (agent-infra#4416): `mandate_sh` was a duplicate of
# `spawn-gate.sh::mandate_preflight_lib` that had already drifted once (#3377 review), and since the
# reviewer now runs through that file's `run_agent` there is exactly ONE copy to keep in sync —
# `mandate-preflight.test.sh` §E6 asserts there is no second list left here.
#
# The validator is resolved from the SAME homes as every other shared module here (`$O` is what the
# daemon executes; the directory is the fallback for a box whose $O predates this change). The rules
# are NOT re-implemented here: this is one `bash brief-gate.sh` call, and the section it splices is
# the same canonical text every other caller splices.
#
# ⛔ WHY THE REVIEWER NEEDS IT TOO, even though a review looks like the opposite of a research pass:
# both measured defects would have passed a reviewer that only checked the diff. A reviewer told to
# judge a change against a PREMISE, without first reading the tracker's record of that premise,
# approves a well-formed diff of the wrong work. The CONTRADICTION TEST line is the same question the
# adoption rule already asks, asked at the one moment the answer is still cheap.
brief_gate_sh=""
for _bg in "$O/brief-gate.sh" "$_M1_HERE/brief-gate.sh" "${AGENT_INFRA_PATH:-}/scripts/orchestrator-harness/brief-gate.sh" "${HOME:-}/.pi/agent/scripts/brief-gate.sh"; do
  [ -n "$_bg" ] && [ -f "$_bg" ] && { brief_gate_sh="$_bg"; break; }
done
if [ -z "$brief_gate_sh" ]; then
  echo "[merge $PR] FATAL: brief-gate.sh not found (looked in $O, ${_M1_HERE:-<unresolved>}, \$AGENT_INFRA_PATH/scripts/orchestrator-harness, ~/.pi/agent/scripts) — refusing to pay for a review whose brief nothing validated (#2258)" >> "$L.log"
  echo "[merge $PR] FATAL: brief-gate.sh missing — no reviewer started" >&2
  exit 78
fi
# ⛔ THE REVIEW ROUND IS AN INPUT TO THE BRIEF (#3441). Before this change the brief generator had
# NO round input at all, so a round-7 review was briefed exactly like a round-1 one and the "past
# round 3, research the field" mandate could not be expressed, let alone enforced.
#
# ⛔ THIS BLOCK ONLY **DECIDES** THE NUMBER. IT DOES NOT WRITE IT (fresh review of #3441, P2 — the
# earlier text claimed both "the counter is bumped here" and "this block only decides the number"
# two paragraphs apart, and a reader had three mutually inconsistent accounts of where the counter
# moves). There is exactly ONE write, and it is at the review's INGRESS: below `run_agent` and below
# its refusal arms, guarded on `AGENT_STARTED`. See the note at that write for why each of the
# three candidate placements was wrong.
#
# ⛔ THE FIRST DRAFT BUMPED IT INSIDE `rev_budget_spend` AND THAT WAS WRONG — a fresh review caught it,
# and the reason is worth keeping: `rev_budget_spend` runs ONLY on the NO-VERDICT paths
# (`review_abandoned_record`, `review_state_record`'s NO-VERDICT arm), so a review that produced a
# verdict — the normal case, and EVERY `chain-<N>` / `fix-one` review, which pass no `REV_PAID` —
# never incremented. The per-PR ceiling was therefore inert on those paths and the briefed round was
# permanently stale (a round-7 review briefed as round 1 forever, with no UNKNOWN line, because the
# counter WAS readable). The counter counts REVIEWER RUNS.
#
# ⛔ `REV_PAID=1` (the controller dispatched this review) no longer implies "already counted": the
# controller does not write the round at all — see the single-writer note at the `run_agent` call. So
# every path pays by the same rule.
_rr_f="${O:-}/state/reviewround-$PR"
_rr_unknown_note=""
# ⛔ ONE COERCION FOR THIS FILE, CALLED TWICE (fresh review of #3441, P1): the round block at the top
# needs the book to compute the round, and the CEILING check below the claim block needs it again to
# decide whether a round may be bought at all. Two copies of the nine-digit rule would be two rules.
# Nine digits max, the file's own `is_limit` bound: `$(( 10#… ))` on a longer value wraps into a
# NEGATIVE round, which is neither 0 nor >= the threshold and would silently skip the mandate.
_rr_read_book() { # -> n (absent ⇒ 0; anything else unreadable/oversized ⇒ 999999999, never 0)
  local f="$_rr_f" v=""
  # ⛔ `-e`, NOT `-f` (round-15 review, P3): a NON-REGULAR book — a stray DIRECTORY at
  # `state/reviewround-<PR>`, which is the corruption this very tree's remedies name ("rm -rf a stray
  # directory named parked-$PR") — failed `-f` and therefore read as ABSENT, i.e. round 0 = a FULL
  # budget. `read` then fails on it, `v` stays empty, and the coercion below turns that into
  # 999999999. Only a genuinely MISSING path is round 0.
  [ -e "$f" ] || { printf '0\n'; return 0; }
  # ⛔ AND A NON-REGULAR BOOK MUST NOT BE OPENED AT ALL (fresh review of #3441, P2 — MEASURED HANG).
  # `-e` is true for a FIFO, and `read -r v < fifo` BLOCKS on open until some writer appears — measured
  # `rc=124` under a 5 s bound, on BOTH readers. The DIRECTORY case below was already caught by the
  # coercion (the `read` fails, `v` stays empty, 999999999), but a FIFO never returns at all: on
  # `orch-loop.sh` that is the CONTROLLER'S OWN LOOP wedged with no log line — worse than the park the
  # README promises, and a different failure mode from the fail-closed one this block documents. So the
  # gate is `-f`: absent ⇒ round 0, exists-but-not-a-regular-file ⇒ the writer's 9-digit ceiling (the
  # same answer a directory gets), and the FIFO is never opened. `-e` stays FIRST because "absent" and
  # "corrupt" are different answers and only a genuinely missing path may read as a full budget.
  [ -f "$f" ] || { printf '999999999\n'; return 0; }
  read -r v < "$f" 2>/dev/null || true
  # ⛔ AN UNREADABLE BOOK IS NOT ROUND ZERO — IT IS THE WRITER'S OWN 9-DIGIT CEILING. Coercing a
  # corrupt or oversized value to 0 handed it a FULL budget, i.e. it RESET the ceiling: the fail-open
  # mirror of the write clamp below (that one stops this file CREATING such a book; this one stops a
  # book corrupted any other way from buying unlimited rounds). `orch-loop.sh::review_round_read`
  # coerces identically, and the two readers must not disagree about the same file.
  case "${v:-}" in
    ''|*[!0-9]*) printf '999999999\n' ;;
    *) if [ "${#v}" -le 9 ]; then printf '%s\n' "$(( 10#${v} ))"; else printf '999999999\n'; fi ;;
  esac
}
_rr_prev="$(_rr_read_book)"
if [ "${REV_PAID:-0}" = "1" ]; then
  # The controller paid and recorded. Prefer the round it named; fall back to the book, then to 1.
  _rr_env="${REV_ROUND:-}"
  case "${_rr_env:-}" in ''|*[!0-9]*) _rr_env="" ;; *)
    if [ "${#_rr_env}" -le 9 ]; then _rr_env=$(( 10#${_rr_env} )); else _rr_env=""; fi ;; esac
  # ⛔ MONOTONE, AND NEVER FREE (fresh review of #3441, P2; the same class as recorded finding 4). The
  # caller's round is a FLOOR, never the value written. Taken verbatim it let a `REV_PAID=1` ingress
  # with a missing or STALE `REV_ROUND` review at the round ALREADY spent and write that same number
  # back — a reviewer ran and the ceiling lost a round, the fail-open mirror of the load-gate arm
  # below. `max(caller, book + 1)` also means the counter can never move BACKWARDS: a caller-supplied
  # number below the book cannot overwrite a higher one. ⛔ THAT IS A DEFENCE, NOT A DESCRIPTION OF
  # TODAY'S CALLERS — there is no second writer to race (round 4 review, P2: an earlier version of
  # this note justified `max()` by "the controller can write a higher round before this file writes",
  # which is false on both halves: this commit DELETED that writer, and the read below happens long
  # before the write, so a late write would LOWER the value, never raise it). The floor is here so a
  # future caller — `REV_PAID` is a plain env var any operator path can set — cannot buy a free round.
  REVIEW_ROUND=$(( _rr_prev + 1 ))
  if [ -n "${_rr_env:-}" ] && [ "${_rr_env}" -ge "$REVIEW_ROUND" ]; then REVIEW_ROUND="$_rr_env"; fi
  # ⛔ THE WRITE IS BOUNDED LIKE THE READ — the clamp sits AFTER the whole `if`/`else` so it covers
  # BOTH branches (round 7 review, P2: it was first put inside this branch, so the NON-`REV_PAID`
  # branch — every `chain-<N>` / `fix-one` review, the majority path — still wrote an unbounded
  # `_rr_prev + 1`). ⛔ THIS PARAGRAPH USED TO SAY that both readers "coerce to 0 and the ceiling
  # RESETS", WHICH IS FALSE AT THE SHIPPED CODE (round-17 review, P3): both readers clamp a >9-digit
  # book to 999999999 — EXHAUSTED, not reset. ⛔ AND IT USED TO FOLLOW THAT WITH an inference ("so a
  # 10-digit value can never be written"), which is FALSE AS AN INFERENCE, corrected in the same round
  # that wrote it (fresh review of #3441, P3): the ceiling check runs ONCE, before the spend, and the
  # spend re-reads the book — so the guarantee that the book stays 9 digits is the IN-SPEND clamp in
  # `review_round_spend`, not the ceiling check. What this top-of-file clamp guarantees is narrower and
  # stated at its own line below. See the two clamp notes there.
  # ⛔ `0` IS UNKNOWN, NOT ROUND ZERO (round 4 review, P3). `brief-gate.sh`'s `brief_gate_round_norm`
  # maps an unreadable round to 0, and its comparable mandate is skipped at 0 — so this file must
  # treat 0 the same way or the two halves of one feature disagree about the same value. It did: a
  # caller sending `REV_ROUND=0` was "usable" for the arithmetic and therefore SILENCED the
  # disclosure, even though the note's own text is "no usable REV_ROUND". The one degenerate value a
  # caller can actually send was the one that suppressed the signal.
  if [ "${_rr_env:-}" = "0" ]; then _rr_env=""; fi
  # The disclosure is HELD, not logged here: `$L.log` is truncated further down and this note would
  # not survive a run that gets past the claim block (see `_rr_unknown_note`'s emit site).
  if [ -z "${_rr_env:-}" ] && [ "$_rr_prev" -eq 0 ]; then
    _rr_unknown_note="[merge $PR] review round UNKNOWN (REV_PAID=1 but no usable REV_ROUND and no state/reviewround-$PR) — briefing this review as round 1; the comparable-practice mandate of the later rounds is NOT applied to it"
  fi
else
  # ⛔ THE ROUND IS COMPUTED HERE BUT **WRITTEN** JUST BEFORE THE REVIEWER STARTS (round 2 review, P1).
  # This block runs at the top of the file, and everything between it and `run_agent` can exit WITHOUT
  # a reviewer: a duplicate invocation or a claim race (`exit 0`), and — the common one on this repo —
  # a merge-only pass where evidence already exists at the head, which takes the rail and `exit 0`
  # before any review. Writing here made `state/reviewround-<PR>` count MERGE ATTEMPTS, so the counter
  # climbed to `MAX_REVIEW` with zero reviews and `orch-loop.sh` then refused a GENUINE review and
  # parked the PR with a reason claiming an exhausted budget it had never spent — the exact
  # false-diagnosis class the round-1 review caught in the other direction. The value is computed here
  # because the brief below needs it; the spend happens at the review (see `_rr_f` write at the
  # `run_agent` call).
  REVIEW_ROUND=$(( _rr_prev + 1 ))
fi
# ⛔ THE WRITTEN VALUE IS BOUNDED LIKE THE READ ONE, FOR BOTH BRANCHES (round 7 review, P2).
# `_rr_prev` is bounded to 9 digits when READ (`_rr_read_book`, above), but nothing bounded what was
# WRITTEN. A book at 999999999 (set in ONE run by `REV_PAID=1 REV_ROUND=999999999` — the very caller
# the floor defends against) would make a LATER SPEND write 1000000000, TEN digits.
# ⛔ WHAT THAT WOULD DO, AND WHAT IT WOULD NOT (fresh review of #3441, P3 — THIS PARAGRAPH USED TO BE
# FALSE, in the very section whose earlier copy was corrected; the correction sat 30 lines above the
# surviving falsehood, which is the trap `AGENTS.md` §Finding Verification names: a marker steers a
# reader away from re-checking the sentence it did not fix). It said the 10-digit value "both this
# reader and `orch-loop.sh`'s `review_round_read` coerce to 0 — so THE PER-PR CEILING RESETS and every
# later review is free". NEITHER READER COERCES TO 0: both clamp anything over 9 digits to 999999999,
# i.e. EXHAUSTED, so the ceiling cannot be reset by a long book at all.
# ⛔ AND A SECOND CORRECTION, BECAUSE THE FIX FOR THE FIRST ONE OVERCLAIMED (fresh review of #3441, P3,
# MEASURED). The previous version of this paragraph said the 10-digit write is "UNREACHABLE anyway —
# `_rr_ceiling_hit` refuses at `book >= max` above, before either spend site can run". THAT IS FALSE FOR
# THE SPEND SITES OF THE RUN THE CEILING **ALREADY ALLOWED**: the check reads the book once, near the
# top, and both spend sites run after it — the ingress spend below `run_agent`, and the EXIT recorder,
# which can fire up to `REVIEW_TIMEOUT` later. The write re-reads the book at that moment (the floor
# re-derivation above), so a book that advanced past 9 digits WHILE the review was running hands the
# clamp a 10-digit candidate. Measured on a copy: seed the book at 8 so `_rr_ceiling_hit 8 10` ALLOWS
# the review, advance the book to 999999999 during it, then spend — shipped (clamp present) leaves
# 999999999, and with this line deleted the book becomes 1000000000. What is genuinely unreachable is
# only the NEXT RUN's spend: that run's ceiling check refuses at `book >= max` before it can spend.
# ⛔ SO THE CLAMP BELOW IS **CANONICALISATION**, AND SAYING WHICH ONE IS WHICH IS THE POINT (fresh
# review of #3441, P3). The WRITER's in-spend clamp is the reachable, load-bearing one (see the note at
# the spend's re-derivation: a book that moved past 9 digits DURING an already-allowed review). This
# top-of-file one keeps the value ASSIGNED HERE a 9-digit numeral, and what it guarantees is exactly
# that assignment — it does NOT make a 10-digit write impossible (the spend's own clamp does, in
# `review_round_spend` below). ⛔ IT ALSO RESTS ON AN UNSTATED INVARIANT (fresh review of #3441, P3): the
# `book >= max` refusal below only bounds this value if the book is never LOWERED (or removed, which
# `_rr_read_book` reads as round 0 = a free budget) between the read above and the ceiling check. The
# shipped clearers target dead or converged PRs and no path was found that lowers a LIVE PR's book in
# that window, so the invariant holds today and is named here rather than assumed.
if [ "${#REVIEW_ROUND}" -gt 9 ]; then REVIEW_ROUND=999999999; fi

# ⛔ THE ONE WRITE, DEFINED **HERE** — BEFORE `run_agent` AND BEFORE THE TRAP (round 10 review, P1).
# Round 9 put this helper next to the ingress call, i.e. AFTER `run_agent` had already been invoked, so
# the EXIT trap could never reach it: a TERM/OOM during the review fired the trap while only the
# `: `-stub at the trap registration existed, and the reaped reviewer's round was still never spent.
# A helper the trap must call has to exist before the thing it guards. `_rr_written` makes the two
# callers idempotent, so a normal run cannot double-spend, and there is still exactly ONE write into
# the counter (the printf below), which is the property `(c4g)` pins.
# ⛔ AND IT MUST BE IDEMPOTENT RATHER THAN CONDITIONAL, because the recorder path and the ingress path
# are the SAME spend observed at two moments, not two spends.
_rr_written=0
_rr_banked=0
review_round_spend() {
  [ "${_rr_written:-0}" = "1" ] && return 0
  # ⛔ A REPORT-ONLY BOX DOES NOT BANK A ROUND (fresh review of #3441, P2). `MAX_REVIEW=0` means "this box
  # buys no reviewer rounds" (README §4, ARCHITECTURE, `orch-loop.sh::review_ceiling_report_only`). This
  # ingress cannot dispatch-nothing — a direct caller asked for the review — but it MUST NOT SPEND, or the
  # counter climbs on a box configured to buy none and restoring the knob parks every such PR with a
  # false `REVIEW-CEILING … rounds=<n+1>/10` diagnosis. Measured before this guard: book 10, MAX_REVIEW=0
  # → exit 0 and the book became 11.
  # `_rr_report_only` is the ONE reading of "this box buys no reviewer rounds" — the same coercion
  # `_rr_ceiling_hit` uses, defined beside it, so a leading-zero or oversized spelling cannot mean one
  # thing to the ceiling and another to the spend. It is FALSE for a garbage or oversized knob (both
  # coerce to the documented default 10), which is the fail-closed direction: an unreadable knob banks
  # rounds rather than silently earning a free review budget.
  if _rr_report_only "${MAX_REVIEW:-}"; then
    echo "[merge $PR] MAX_REVIEW=$MAX_REVIEW (REPORT-ONLY) — no review round is BANKED and state/reviewround-$PR is left untouched, so a later restore of this knob does not find rounds this box never bought (the ceiling itself is disabled on this ingress; the controller's dispatch arm is the half that buys nothing)" >> "$L.log" 2>/dev/null || true
    _rr_written=1
    return 0
  fi
  # ⛔ THE VALUE WRITTEN IS RE-DERIVED HERE, FROM A FRESH READ (fresh review of #3441, P3 — MEASURED
  # REFUND). `$REVIEW_ROUND` was computed at the TOP of this file, ~1400 lines above this write, while
  # the ceiling check that runs in between reads the book FRESH precisely because "a concurrent reviewer
  # on this box may have written the book since". Those two facts cannot both be right: if another
  # reviewer wrote a HIGHER round into the book, this write put the LOWER top-of-file value back and
  # REFUNDED a round — the fail-open mirror of the `max()` floor above, and the exact interleaving the
  # fresh read exists to survive. Measured: book 5 ⇒ `REVIEW_ROUND=6` at the top; a concurrent writer
  # sets the book to 7; the spend wrote 6, so the next review reused round 7. The floor is re-applied
  # here so the "the counter can never move BACKWARDS" claim above is TRUE at the write and not only at
  # the assignment, and the 9-digit clamp is re-applied with it (a book at 999999999 would otherwise
  # make `+ 1` a TEN-digit write, which both readers coerce back to the ceiling).
  local _rr_prev_now
  _rr_prev_now="$(_rr_read_book)"
  if [ "$_rr_prev_now" -ge "$REVIEW_ROUND" ]; then
    REVIEW_ROUND=$(( _rr_prev_now + 1 ))
    # ⛔ THIS CLAMP IS LOAD-BEARING AND REACHABLE, NOT CANONICALISATION (fresh review of #3441, P3,
    # MEASURED) — unlike the top-of-file one ABOVE, which bounds only the value assigned there. The book
    # is re-read HERE, after `_rr_ceiling_hit` has already ALLOWED this review, so a book that reached
    # 999999999 while the reviewer ran makes `+ 1` a TEN-digit value. Measured on a copy: book at
    # 999999999, round in hand 5 — shipped leaves 999999999; with this line deleted the book becomes
    # 1000000000. Nothing unsafe ships either way (both readers coerce a long book to 999999999), but
    # the writer would emit a numeral its own readers must launder, so the clamp is what keeps
    # "the book is always a 9-digit numeral" an invariant rather than a hope. `(c4o)` drives it.
    [ "${#REVIEW_ROUND}" -gt 9 ] && REVIEW_ROUND=999999999
  fi
  # ⛔ THE WRITE IS ATOMIC — A SIBLING, THEN A RENAME (fresh review of #3441, P2: a TORN book PARKS a
  # healthy PR). A `printf` redirected STRAIGHT ONTO the counter truncates before it writes, and BOTH readers coerce an EMPTY book
  # to 999999999 on purpose (an unreadable book is corruption, never round 0 — see `_rr_read_book`
  # above). A controller that reads inside that window therefore parks a healthy PR with
  # `REVIEW-CEILING … rounds=999999999/10` and a reason asserting a spent budget that was never spent:
  # the false-diagnosis class this whole change exists to close. A rename is atomic, so no reader can
  # observe a partial book.
  # ⛔ AND THE REDIRECT WORD MUST BE A VARIABLE THAT DOES NOT SPELL THE COUNTER (fresh review of
  # #3441, P3 — this note used to state the rule WRONG, and the wrong version is the one a tidy would
  # implement). The temp's VALUE is `${_rr_f}.new.$$`, which does name the counter — that is fine and
  # intended. What keeps the `(c4g)` census at ONE counted write is the INDIRECTION: the census matches
  # the redirect's WORD, and `> "$_rr_new"` spells no counter, so only the rename below counts.
  # Inlined (the temp path spelled literally in the redirect) the very same write becomes a SECOND
  # census match and `(c4g)` reddens (measured) — so the invariant to preserve is the VARIABLE, not the
  # name. (This note deliberately does not quote that spelling: the census reads comments too, and a
  # comment that quoted it would redden the arm it is explaining.)
  # ⛔ AND THE RENAME MUST BE ABLE TO LAND. `mv` where the DESTINATION is an existing DIRECTORY moves
  # the temp INSIDE it and exits 0 — the `||` failure group below would then never run, the temp would
  # be left behind, and a reader would coerce the directory to 999999999 and park a healthy PR: the
  # same false-`REVIEW-CEILING` diagnosis this atomicity exists to prevent, reached by a non-torn route.
  # `[ ! -d "$_rr_f" ]` makes that case take the failure branch, which is the half that SPEAKS.
  local _rr_new="${_rr_f}.new.$$"
  # ⛔ THE CHAIN IS A GROUP, SO A FAILED REDIRECT'S OWN ERROR IS SUPPRESSED WITH THE REST (fresh review
  # of #3441, P3 — MEASURED LEAK). Redirections apply LEFT TO RIGHT, so a `2>/dev/null` written AFTER
  # `> "$_rr_new"` cannot retract the shell's own `Permission denied` / `No such file or directory`
  # for THAT redirect: it was already printed to the failing command's stderr (measured on a read-only
  # `state/` and on a missing one). The group puts the whole chain behind one redirection. This is the
  # same trap this file already documents on the sibling seam, repeated here by accident.
  { printf '%s\n' "$REVIEW_ROUND" > "$_rr_new" \
      && [ ! -d "$_rr_f" ] && mv "$_rr_new" "$_rr_f"; } 2>/dev/null \
    || { rm -f "$_rr_new" 2>/dev/null; echo "[merge $PR] review round counter $_rr_f CANNOT BE WRITTEN (unwritable, or a DIRECTORY stands at the path) — this review is round $REVIEW_ROUND and the book is UNCHANGED. ⛔ THE CONSEQUENCE IS A FALSE DIAGNOSIS, NOT AN INERT BOUND: both readers coerce a book they cannot read to 999999999, so the NEXT review of this PR is PARKED with REVIEW-CEILING rounds=999999999/10 and a reason claiming a spent budget nobody spent. Nothing clears that automatically — a CLEAN verdict and MERGED/CLOSED both go through a removal that a DIRECTORY defeats — so repair the path by hand: rm -rf '$O/state/reviewround-$PR' (rm -f will NOT remove a directory, and every site swallows its failure). The per-head budget still binds meanwhile." >> "$L.log" 2>/dev/null || true; _rr_written=1; return 0; }
  # ⛔ `_rr_banked` IS THE RECORD THAT THE BOOK ACTUALLY MOVED (fresh review of #3441, P3). `_rr_written`
  # cannot answer that: it is set to 1 by the REPORT-ONLY branch above and by the FAILURE branch just
  # above, both of which leave the book UNTOUCHED. The EXIT recorder read `_rr_written` and echoed
  # "round N spent" unconditionally, so a grep for `spent` found a spend that never happened — the same
  # claim-stronger-than-its-proof class as the false `REVIEW-CEILING` diagnosis this change removes.
  # ⛔ AND THAT IS WHY THE FAILURE BRANCH ENDS IN `return 0` (verifier of this fix round, P1-class — the
  # FIRST version of this fix set `_rr_banked` unconditionally after the `||` chain, so a FAILED write
  # still marked the round banked and the EXIT recorder still printed "round N spent" beside
  # "CANNOT BE WRITTEN — book UNCHANGED": the exact defect this paragraph describes, reintroduced by the
  # paragraph's own flag. MEASURED by that verifier against the shipped functions: a directory planted at
  # the counter produced both log lines, and no suite arm pinned it). `_rr_written=1` still suppresses the
  # EXIT hook's retry on that path — a write that failed once is not retried by the recorder — but nothing
  # sets `_rr_banked` unless the rename LANDED. `(c4r2)` drives both shapes through the recorder.
  _rr_banked=1
  _rr_written=1
}
# The EXIT hook. Registered on the trap, so it survives TERM/INT/an unexpected death, and it is inert
# on every path where the ingress already paid (`_rr_written=1`) or no reviewer started.
# ⛔ BOTH FLAGS, NOT JUST `AGENT_STARTED` (round 11 review, P1 — A REGRESSION I INTRODUCED).
# `AGENT_STARTED` is set BEFORE `pi` launches, and the load arm below cleared only `REV_STARTED`, so an
# `AGENT_STARTED`-only gate SPENT A ROUND ON A LOAD REFUSAL (rc 76) — reintroducing the exact round-4
# P1 this file documents as closed, and parking an UNREVIEWED PR with `REVIEW-CEILING rounds=10/10`
# and "has a DIAGNOSIS to report". `REV_STARTED` is the flag every refusal arm clears and the one the
# #2971 recorder already trusts, so requiring BOTH means: a reviewer was ordered (`REV_STARTED=1`) AND
# the spawn actually happened (`AGENT_STARTED=1`). The load arm now clears both too — because the two
# flags must never disagree about whether a reviewer could have run.
review_round_spend_at_exit() {
  [ "${REV_STARTED:-0}" = "1" ] || return 0
  [ "${AGENT_STARTED:-0}" = "1" ] || return 0
  [ "${_rr_written:-0}" = "1" ] && return 0
  [ -n "${REVIEW_ROUND:-}" ] || return 0
  review_round_spend
  # ⛔ THE ECHO IS GATED ON THE BOOK ACTUALLY MOVING (fresh review of #3441, P3). It was unconditional,
  # so a `MAX_REVIEW=0` (REPORT-ONLY) run wrote both "no review round is BANKED" and "review round N
  # spent by the EXIT recorder" into the same log — and an operator grepping for `spent` finds the
  # second. When nothing was banked the spend path has ALREADY spoken (its own bridge line names why), so
  # the honest output here is silence rather than a second, contradicting sentence.
  [ "${_rr_banked:-0}" = "1" ] || return 0
  echo "[merge $PR] review round $REVIEW_ROUND spent by the EXIT recorder — the reviewer RAN and was reaped before the ingress could write it" >> "$L.log" 2>/dev/null || true
  return 0
}

REVIEW_RESEARCH_BRIEF="$(bash "$brief_gate_sh" --section reviewer "$REVIEW_ROUND")" || {
  echo "[merge $PR] FATAL: brief-gate.sh --section reviewer (round $REVIEW_ROUND) failed — refusing to pay for a review whose brief omits the research contract (#2258)" >> "$L.log"
  exit 78; }

# ⛔ NAME THE DESTINATION (#3009): the reviewer brief below reads the PR head with
# `git show origin/$BR:<path>`, which needs a REMOTE-TRACKING ref. A bare `fetch origin "$BR"` only
# creates one when the clone's configured refspec maps that source — true on a full clone, FALSE on a
# cell's single-branch clone (`+refs/heads/main:refs/remotes/origin/main`), where every `git show` in
# the brief fails and the reviewer reviews a branch it cannot read. The `+` tolerates force-pushes.
git fetch origin "+refs/heads/$BR:refs/remotes/origin/$BR" --quiet 2>/dev/null || true   # external (other-machine) branches may not be fetched locally

# HEAD is resolved BEFORE the claim: the cross-box claim key is <PR>-<head-sha12> (claim_key()
# truncates the sha to 12), not <PR>
# (agent-infra#1709 rec 1). It is also the key record-review/needsfix already use.
HEAD="$(gh pr view "$PR" --repo "$OR" --json headRefOid --jq .headRefOid 2>/dev/null)"

# ── THE PAID-REVIEW BAIL MARKER (agent-infra#4416) ──────────────────────────────────────────────
# `state/revbail-<PR>-<head>` says ONE thing: "this invocation did no reviewer work, so the attempt the
# controller BOOKED IN ADVANCE (`REV_PAID=1`, `state/reviewdisp-<PR>`, `orch-loop.sh`) was never used."
# The controller pre-increments that counter before it spawns (Mac is its single writer — the recorded
# #2653/#2971 decision, and `cell-remote-dispatch.sh`'s Rule A) and cannot see this process's outcome,
# so without a marker a refusal, a claim race or a signal death consumes a PAID review round and, at
# `MAX_REVIEW_TRIES`, parks a PR nobody reviewed. `orch-loop.sh::refund_bailed_reviewer` consumes it,
# BELOW the parked guard and strictly before `review_disp_decide`.
# ⛔ GATED ON `REV_PAID=1` AND A VALID 40-HEX HEAD, and both halves are load-bearing:
#   * `REV_PAID=1` only. The `chain-<N>` / `fix-one.sh` / hand-run ingresses pass no `REV_PAID`, and on
#     those paths THIS file is the one that spends the counter (`rev_budget_spend`). Emitting a bail
#     there would ask the controller to refund an attempt it never bought — an invented credit, the
#     mirror of the double-count `rev_budget_spend` already refuses.
#   * `_is_sha40 "$HEAD"`. The marker's key IS the head: an empty or partial head collapses two heads
#     into one key, so a bail written for head A would refund a dispatch at head B. An unresolvable head
#     is the #1717 case that parks before any review is bought, so there is nothing to refund anyway.
# ⛔ WRITING IS BEST-EFFORT ON THE FILE AND LOUD IN THE LOG, on purpose: a refusal path must not be
# turned into a crash by an unwritable `state/`, but a silent no-write is how a refund disappears.
_m1_write_revbail() { # _m1_write_revbail <why>
  local _rb_why="${1:-unknown}" _rb_f
  [ "${REV_PAID:-0}" = "1" ] || return 0
  _is_sha40 "${HEAD:-}" || return 0
  _rb_f="$O/state/revbail-$PR-$HEAD"
  if [ ! -L "$_rb_f" ] && { [ ! -e "$_rb_f" ] || [ -f "$_rb_f" ]; } && { : > "$_rb_f"; } 2>/dev/null; then
    echo "[merge $PR] revbail: no reviewer work was done ($_rb_why) at head=$HEAD — wrote state/revbail-$PR-$HEAD so the controller refunds the review-dispatch attempt it pre-booked (REV_PAID=1); the marker is consumed by orch-loop.sh::refund_bailed_reviewer, before review_disp_decide and below the parked guard" >> "$L.log" 2>/dev/null || true
  else
    echo "[merge $PR] WARN revbail: no reviewer work was done ($_rb_why) at head=$HEAD, but state/revbail-$PR-$HEAD COULD NOT BE WRITTEN (symlink, FIFO/non-regular, directory, or unwritable state/) — the pre-booked attempt cannot be refunded until the path is repaired" >> "$L.log" 2>/dev/null || true
  fi
  return 0
}

# ── single-owner claim: local lock, then the cross-box git-ref claim ──────────
# Three paths reach this script: chain-<N> (waits for a lane's PR), fix-<PR>, and the
# controller's merge sweep. Only the last two are visible to the controller by session name,
# so without a shared claim a freshly opened PR gets TWO concurrent reviewers racing the same
# head: duplicate evidence comments, duplicate record-review writes, and an
# ISSUES/CLEAN interleaving where one worker's needsfix marker lands after the other merged.
# Atomic noclobber create is the lock; the controller also tests this file.
# ⛔ THE LOCK MUST BE TAKEN BEFORE THE LOG IS TRUNCATED. The loser below appends its refusal to
# the winner's log; if the truncation ran first, the loser would wipe the live worker's log (and
# the "cross-box claim: acquired …" evidence this ordering exists to protect) on its way to
# discovering it does not own the PR. (P2, 2026-10-14 review round.)
CLAIM="$O/state/mergeclaim-$PR.lock"
claim() { ( set -o noclobber; echo $$ > "$CLAIM" ) 2>/dev/null; }
if ! claim; then
  # ⛔ THE CLAIM PID IS A FILE READ, NOT A SEAM (round-26 review, P1). This was `cat "$CLAIM"`, and the
  # lane's PATH reaches this line (`lane-merge.sh` launches the chain with inherited env, `chain-merge.sh`
  # PREPENDS to PATH, and this script is exec'd as `bash "$O/merge-one.sh"`), so a `cat` answering 0 for
  # `*.lock` makes a LIVE owner look stale: the branch removes its lock and spawns a competitor on the
  # same head. Measured: control refused with "pid N already owns this PR"; shimmed, the second worker
  # took PR 9999 while pid N was alive — two reviewers against one head, duplicate markers. Builtin read.
  OPID=0; [ -f "$CLAIM" ] && { IFS= read -r OPID < "$CLAIM" || true; }; [ -n "$OPID" ] || OPID=0
  case "${OPID:-0}" in ''|*[!0-9]*) OPID=0 ;; esac
  if [ "${OPID:-0}" -gt 0 ] && kill -0 "$OPID" 2>/dev/null; then echo "[merge $PR] pid $OPID already owns this PR — exiting" >> "$L.log"; declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "duplicate-invocation:pid-$OPID-owns-the-claim"; exit 0; fi
  rm -f "$CLAIM"
  claim || { echo "[merge $PR] claim race — exiting" >> "$L.log"; declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "claim-race"; exit 0; }
fi
# ⛔ Same defect as orch-loop.sh, on the per-PR claim (§5.1b): a RETURNING INT/TERM handler
# resumes the interrupted command loop, so a TERM removed the claim while this worker kept
# reviewing and merging, and the controller could spawn a second worker for the same head. The
# handlers TERMINATE; the claim is released by the EXIT trap alone. Measured on /bin/bash 3.2.57:
# `exit 143` from a TERM handler still runs the EXIT trap (rc=143); an untrapped INT is ignored
# outright (still alive after 3s), so INT is trapped rather than dropped. (agent-infra#1715)
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'rm -f "$CLAIM"' EXIT

# ── THE SIGNAL HANDLER (#1715 + agent-infra#4416) ───────────────────────────────────────────────
# ⛔ THREE THINGS ARE TRUE AT ONCE HERE, AND EACH HAS BITTEN: the traps above must still be the
# first thing installed (a TERM before this line must not be a RETURNING handler — the #1715 defect),
# the process MUST still exit with the signal's status, and everything the process owns must be torn
# down exactly ONCE. So the handlers above are immediately RE-INSTALLED with the one below, which:
#   * HUP is trapped NOW, which it was not: `cell-remote-dispatch.sh` and `dispatch-merge.sh` end a
#     worker with `tmux kill-session`, and a shell killed by SIGHUP with only an EXIT trap does NOT
#     run that trap (measured on /bin/bash 3.2.57, `lane.sh:422-427`) — so the claim, the round record
#     and the `revbail` marker were all skipped on the fleet's most common kill path.
#   * The teardown is IDEMPOTENT and OWNED BY THE PARENT SHELL. `trap_is_owner_shell` is the shared
#     predicate: a subshell that inherited this handler clears its own traps and exits without touching
#     the parent's reviewer process group, its claims or its markers.
#   * `run_agent_terminate` is called when it exists, so the reviewer's process group and its lane
#     registry record are reaped by the same primitive `spawn-gate.sh` uses on its own signals — rather
#     than being reaped by nothing.
# ⛔ THE OWNER SHELL DOES **NOT** CLEAR THE `EXIT` TRAP, AND THAT IS DELIBERATE. It is the only thing
# that releases the landing claim, the per-head claim and the local lock, and (below) writes the
# abandoned-review record — and `exit` from a signal handler still runs it (rc preserved, measured).
# The NON-owner branch DOES clear it: a subshell must never run the parent's claim release.
# ⛔ AND A PRE-LAUNCH SIGNAL MUST NOT SPEND A ROUND. `AGENT_STARTED` is written immediately before the
# `pi` spawn inside `run_agent` (agent-infra#4416), so `[ "$AGENT_STARTED" != 1 ]` is exactly "the
# reviewer never started": `REV_STARTED` goes back to 0 so `review_round_spend_at_exit` stays inert,
# and the paid dispatch attempt is refunded through `revbail` (REV_PAID=1 only). Without this a TERM
# in the claim/evidence window consumed a round for a review that never ran — the park-with-a-false-
# diagnosis class, reached by a signal instead of a code.
_M1_OWNER_BASHPID="${BASHPID:-$$}"
_M1_OWNER_SUBSHELL="${BASH_SUBSHELL:-0}"
_m1_terminate() { # _m1_terminate <exit-status> <signal-name>
  local _t_rc="${1:-1}" _t_sig="${2:-?}"
  if ! trap_is_owner_shell "${_M1_OWNER_BASHPID:-}" "${_M1_OWNER_SUBSHELL:-}"; then
    trap - EXIT INT TERM HUP
    exit "$_t_rc"
  fi
  # Clear the SIGNAL traps only. The staged EXIT trap (this one, or the widened one installed below
  # once the claims exist) stays armed, so a second signal cannot re-enter this handler and the exit
  # below still releases what this process owns.
  trap - INT TERM HUP
  if declare -F run_agent_terminate >/dev/null 2>&1; then
    run_agent_terminate "$_t_rc" "signal:$_t_sig"
  fi
  if [ "${AGENT_STARTED:-0}" != "1" ]; then
    REV_STARTED=0
    declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "signal:$_t_sig"
  fi
  exit "$_t_rc"
}
trap '_m1_terminate 143 TERM' TERM
trap '_m1_terminate 130 INT' INT
trap '_m1_terminate 129 HUP' HUP

# The log is TRUNCATED here — AFTER the local lock, so a losing duplicate never touches it, and
# BEFORE any cross-box claim evidence is appended, so the "cross-box claim: acquired …" line
# survives. Truncating at the end of the claim block silently deleted that evidence on every run.
# ⛔ AND THE UNKNOWN-ROUND DISCLOSURE IS REPLAYED HERE FOR THE SAME REASON (fresh review of #3441,
# P2). It is appended to `$L.log` by the round block at the top of the file, which runs BEFORE this
# line — so `> "$L.log"` deleted it on every run that got past the claim block, and the one disclosure
# the design relies on when a caller loses the round never survived an actual review. It is held in a
# variable and emitted after the truncation rather than logged in place.
echo "[merge $PR] start $(date) head=$HEAD branch=$BR" > "$L.log"
if [ -n "${_rr_unknown_note:-}" ]; then printf '%s\n' "$_rr_unknown_note" >> "$L.log"; fi

# ── cross-box claim (agent-infra#1709 recs 1-3), TWO KEYS (agent-infra#1952) ───
# The noclobber lock above is atomic on ONE box only: three boxes driving this repo are three
# independent filesystems, so it stops nothing between them. The boxes share exactly one
# durable store — the repository — and creating a ref with `git push` is an atomic CAS.
#
# ⛔ TWO REFS, BECAUSE THEY ANSWER TWO QUESTIONS, AND THE LANDING QUESTION IS THE ONE THAT CANNOT
# BE ANSWERED BY THE HEAD. `refs/claims/<PR>-<sha12>` (below) says "another box is working THIS
# HEAD" — the right question for a review, which a pushed update legitimately re-opens. It cannot
# say "another box is landing THIS PR": two boxes that see one PR at two different heads mint two
# distinct keys, each wins its own CAS, and both proceed (agent-infra#1908 measured exactly that as
# row M3). Landing a merge is the ONE operation in #1908's per-operation table that does not
# tolerate at-least-once — a second attempt lands on a MOVED head with evidence bound to the old
# one — so the landing path takes `refs/claims/pr-<N>` FIRST and the per-head claim SECOND. The
# order is fixed so the two locks are totally ordered and cannot be taken in opposite orders by two
# boxes; both are CAS refusals, never blocking waits, so the worst case is one lost cycle.
#
# FAIL-OPEN, ON PURPOSE. If the claim store is unreachable (network blip, a rejected push for
# an unrelated reason) we proceed and SAY SO in the log. #1709's headline finding is that
# no mechanism guarantees two machines never run the same job, so the design must tolerate
# duplicates: every side effect on this path is idempotent per head (one evidence comment, a
# record-review marker keyed on $HEAD, and `gh pr merge` twice is a no-op). Failing CLOSED
# would stall the whole fleet on one transient error — the strictly worse failure. The log
# line makes the fallback visible rather than silent.
# ⛔ The SAME policy governs the landing key, and it costs more there: a fail-open landing claim
# leaves exactly the per-head-only guarantee this change is about, and the log line is the only
# evidence of it. Consistency is chosen deliberately — a landing claim that failed CLOSED would
# stall one PR on every network blip, and `merge-one.sh` already refuses (`exit 5/6/7`) on the
# contract failures that make a landing unsafe, none of which are network blips.
CROSS_OWN=""
CROSS_RC=0
PR_OWN=""
PR_RC=0

# Release the cross-box claim, BOUNDED to ~20s. `claim_release` is one network push and a
# black-holed connection can hang for minutes; this runs on the EXIT path, so it must not hold the
# process open (P3, 2026-10-14 adversarial review). Returns claim_release's status (1 = nothing to
# release), so a caller can tell a fenced release from a refusal.
# ⛔ THE 20s BOUND IS A DELIBERATE TRADE (P3, second review round, 2026-10-14): it CAN kill a
# release that would eventually have succeeded — a `git push` slower than 20s is TERM'd, the fenced
# push leaves the ref intact, and every box then refuses that head until the lease expires (up to
# `CLAIM_LEASE` = REVIEW_TIMEOUT + _gw + 300; 50 min at the defaults, longer on a box whose gate wait
# is raised). That is accepted because the alternative is strictly worse: an
# UNBOUNDED exit path (and, before the ordering fix above, one that dropped the local lock FIRST)
# lets the controller spawn a second worker for the same head. DO NOT remove the bound — the
# ordering defect it fixes is real. A future improvement is to move the release OFF the exit path
# (a detached retry), not to wait longer here.
release_claim_bounded() {
  local p w rc
  [ -n "${CROSS_OWN:-}" ] || return 1
  claim_release "$REPO" "$PR" "$HEAD" "$CROSS_OWN" >/dev/null 2>&1 &
  p=$!
  ( sleep 20; kill -TERM "$p" 2>/dev/null; sleep 5; kill -KILL "$p" 2>/dev/null ) >/dev/null 2>&1 &
  w=$!
  wait "$p" 2>/dev/null; rc=$?
  kill "$w" 2>/dev/null
  return "$rc"
}

# release_pr_claim_bounded — the SAME bounded release for the LANDING claim (#1952).
# ⛔ TWO BOUNDED RELEASES ON THE EXIT PATH DOUBLES THE WORST CASE TO ~40s, and that is still the
# right trade: both bounds exist to stop a black-holed `git push` holding the process open (and, on
# a chain ingress, the controller waiting on it), and a release that is TERM'd only leaves a claim
# that expires on its own lease — the accepted direction, since every holder here fails SAFE by
# expiring rather than by deleting a peer's ref. Collapsing the two into one concurrent pair would
# save 20s and make the two releases race each other on one connection; not worth the new failure
# mode.
release_pr_claim_bounded() {
  local p w rc
  # ⛔ FALL BACK TO CLAIM_COMMIT, AND ONLY WHILE THE LANDING ATTEMPT IS UNCLASSIFIED (P2,
  # 2026-10-17 review). `PR_OWN` is assigned immediately after `claim_pr_acquire` returns, so a TERM or
  # INT delivered between the successful CAS push and that assignment left PR_OWN empty — and the
  # widened EXIT trap then no-opped, stranding `pr-<N>` on the REMOTE for the whole lease and making
  # the PR unlandable fleet-wide. claims.sh's contract is precisely that `CLAIM_COMMIT` means "the
  # commit THIS attempt may have pushed" (it is cleared at the top of `_claim_acquire_at`), which is
  # exactly the value a release needs; `--force-with-lease` still fences the push on that sha, so a
  # wrong value is a refusal, never a peer's ref removed.
  # ⛔ BUT ONLY IN THAT WINDOW, which is what `PR_RESOLVED` marks: once the landing `case` arms have
  # run, `PR_OWN` is AUTHORITATIVE, and the HEAD claim runs after them — so an ungated fallback would
  # read a HEAD commit as the landing release fence in the one state where the landing attempt was
  # classified as unowned (rc=2, nothing pushed). The release is then doomed (the lease names a commit
  # belonging to another ref, so `--force-with-lease` refuses), the log line names the WRONG claim,
  # and the operator chasing it is sent to the head ref — the same class of defect as the P2 that
  # added the fallback. Gated, a classified landing attempt releases exactly what it owns and nothing
  # else.
  if [ -z "${PR_OWN:-}" ] && [ "${PR_RESOLVED:-0}" = 0 ]; then PR_OWN="${CLAIM_COMMIT:-}"; fi
  [ -n "${PR_OWN:-}" ] || return 1
  claim_pr_release "$REPO" "$PR" "$PR_OWN" >/dev/null 2>&1 &
  p=$!
  ( sleep 20; kill -TERM "$p" 2>/dev/null; sleep 5; kill -KILL "$p" 2>/dev/null ) >/dev/null 2>&1 &
  w=$!
  wait "$p" 2>/dev/null; rc=$?
  kill "$w" 2>/dev/null
  return "$rc"
}

# ⛔ Coerce REVIEW_TIMEOUT BEFORE the arithmetic below (P1, 2026-10-14 adversarial review). On
# /bin/bash 3.2.57 — what the launchd plist invokes — a FAILED arithmetic assignment aborts the
# remainder of the enclosing `if` body and resumes after `fi` with status 0. Reproduced with the
# real merge-one.sh and REVIEW_TIMEOUT=30m: `CLAIM_LEASE=$(( 30m + 1200 ))` aborted the claim block,
# claim_acquire was NEVER called, the log carried NO "cross-box claim" line at all, and the worker
# still reported success. The trigger is plausible because `30m`/`1800s` are VALID for `sleep`, so
# the operator's intended timeout works while the claim silently vanishes. Coerce rather than
# reject: a bad tunable must not cost the fleet its cross-box safety.
if ! is_limit "${REVIEW_TIMEOUT:-1800}"; then
  echo "[merge $PR] REVIEW_TIMEOUT='${REVIEW_TIMEOUT:-}' is not an integer in range (at most 9 digits) — using 1800 (the cross-box lease needs a number that cannot overflow)" >> "$L.log"
  REVIEW_TIMEOUT=1800
fi

# `_M1_MOD` (the work root) is resolved at the top of this file, before the first module is sourced.
if [ -f "$_M1_MOD/claims.sh" ]; then
  # shellcheck source=/dev/null
  . "$_M1_MOD/claims.sh"
  # The lease must OUTLIVE a worst-case review, or another box takes over mid-review and we get
  # the duplicate work this exists to prevent: REVIEW_TIMEOUT (default 1800) + the gate wait
  # below (GATE_POLL_TRIES x GATE_POLL_SECS = 30 x 30s = 900 by default) + the merge itself. Derived, not a bare constant — and passed explicitly,
  # because sourcing claims.sh above sets CLAIM_TTL=1800 and would silently win over a default.
  # Overflow-safe by construction: the guard above leaves REVIEW_TIMEOUT <= 999999999, so this sum
  # is < 2**31. claims.sh clamps the ttl a second time at its own arithmetic site, so a future caller
  # that skips this guard still cannot mint a lease the reader is unable to parse.
  # ⛔ SIZED FROM THE EFFECTIVE WAIT, NOT THE DEFAULT (review round 7 P2-3). The wait is a first-class
  # tunable (`GATE_POLL_TRIES` x `GATE_POLL_SECS`), so a box running `GATE_POLL_SECS=60` has an 1800 s
  # gate wait (30 x 60) and an 1800 + 1800 + 300 = 3900 s lease — longer than the old fixed 3000 s lease, which would then expire mid-wait and let
  # another box acquire the PR and run a DUPLICATE paid review (#1908, the duplicate this lease exists
  # to prevent). Defaults are unchanged: 1800 + (30 x 30) + 300 = 3000.
  # ⛔ `is_limit`, NOT A `case ''|*[!0-9]*` GUARD: that idiom (this file's own header names it) ACCEPTS
  # a leading zero, and `$(( 08 * 30 ))` is an invalid octal — on bash 5 the assignment aborts the
  # shell before CLAIM_LEASE exists (worker dead before the claim and before step 3); on bash 3.2 the
  # failed assignment aborts the enclosing `if` body and resumes with status 0, silently skipping the
  # cross-box claim. That is the P1 class `test-crossbox.sh` 4b/4c protects for REVIEW_TIMEOUT — and
  # this face of it is new, so it is coerced the same way step 3 coerces: to the default.
  if is_limit "${GATE_POLL_TRIES:-30}" && is_limit "${GATE_POLL_SECS:-30}"; then
    _gw=$(( ${GATE_POLL_TRIES:-30} * ${GATE_POLL_SECS:-30} ))
  else
    _gw=900
  fi
  [ "$_gw" -ge 900 ] || _gw=900
  [ "$_gw" -le 86400 ] || _gw=86400
  CLAIM_LEASE=$(( ${REVIEW_TIMEOUT:-1800} + _gw + 300 ))

  # ── the LANDING claim, FIRST (agent-infra#1952) ───────────────────────────────
  # ⛔ THIS IS THE FENCE THE HEAD KEY CANNOT PROVIDE. `claim_acquire` below is content-addressed on
  # $HEAD, so two boxes that see this PR at two different heads each win their own CAS and both
  # review and merge it (#1908 measured it as row M3). Landing a merge is the one operation that
  # does not tolerate at-least-once: `gh pr merge` is NOT pinned to a sha, so the loser's merge
  # lands whatever the head is by then, with the signed marker bound to a head it did not review.
  # `refs/claims/pr-<N>` is taken before the PAID reviewer runs, so the losing box pays nothing, and
  # released on exit so a moved head is landable again next cycle by whichever box gets it.
  # ⛔ TAKEN BEFORE THE HEAD CLAIM, deliberately: the two keys then have one total order across
  # every ingress, so no two boxes can hold them in opposite orders. This claim does not need
  # $HEAD (a PR has an identity without a head), so it is taken even when the head read came back
  # empty — the head claim below still refuses to run in that case, which is fail-closed on the
  # question of whether we know what we are reviewing.
  # ⛔ AN OLD DEPLOYED claims.sh HAS NO claim_pr_acquire, AND THAT IS A NAMED STATE, NOT A SILENT
  # ONE: it is detected explicitly (not left to "command not found" + rc=127 on the `*)` arm) and
  # logged with the remedy, because a box running a pre-#1952 `$O/claims.sh` is degraded to the
  # per-head-only guarantee and nothing else on the path would say so.
  if command -v claim_pr_acquire >/dev/null 2>&1; then
    # ⛔ THE TRAP IS WIDENED HERE — ABOVE THE ACQUIRE, NOT AFTER THE `case` (P2, 2026-10-17 review).
    # It used to be installed ~28 lines below this point, so for that whole window the EXIT trap in
    # force was still the pre-existing `rm -f "$CLAIM"`: a TERM/INT delivered then ran the OLD trap
    # and left `pr-<N>` — already created on the remote — held until the lease expired (up to ~50
    # min), refusing every box. That is strictly worse than the duplicate it prevents. Installed
    # before the acquire, the widening cannot be raced: `release_pr_claim_bounded` no-ops while
    # nothing has been pushed (an empty PR_OWN/CLAIM_COMMIT), so the old-claims.sh `rc=1` and
    # `*)` paths behave exactly as before.
    trap 'release_pr_claim_bounded; rm -f "$CLAIM"' EXIT
    PR_RESOLVED=0
    claim_pr_acquire "$REPO" "$PR" "$CLAIM_LEASE" >/dev/null
    PR_RC=$?
    # ⛔ OWN WHAT THIS ATTEMPT MAY HAVE PUSHED **BEFORE** BRANCHING ON THE RESULT. A TERM between the
    # acquire returning and the `case` arm assigning PR_OWN would otherwise release nothing (see the
    # fallback in release_pr_claim_bounded). rc=1 is the one case that must NOT own anything: a
    # refusal means a peer holds the ref, so nothing of ours exists to release.
    PR_OWN="${CLAIM_COMMIT:-}"
    case "$PR_RC" in
      0) echo "[merge $PR] landing claim: $CLAIM_RESULT" >> "$L.log" ;;
      1) PR_OWN=""; CLAIM_COMMIT=""
         echo "[merge $PR] landing claim REFUSED: $CLAIM_RESULT — another box is landing this PR (at any head); exiting before the paid review" >> "$L.log"
         declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "landing-claim-refused"
         exit 0 ;;
      *) echo "[merge $PR] landing claim UNAVAILABLE (rc=$PR_RC: $CLAIM_RESULT) — proceeding WITHOUT the per-PR exclusion (the per-head claim is the only fence)" >> "$L.log"
         # Same orphan handling as the head claim: the create path can LAND on the remote and fail
         # only the read-back, so release the commit claims.sh surfaced rather than leave the PR
         # unlandable for the whole lease.
         if [ -n "${CLAIM_COMMIT:-}" ]; then
           _orphan="$CLAIM_COMMIT"
           if release_pr_claim_bounded; then
             # The release already happened: clear BOTH so the EXIT trap neither retries it nor picks
             # it up again through the CLAIM_COMMIT fallback.
             PR_OWN=""; CLAIM_COMMIT=""
             echo "[merge $PR] landing claim: released the orphaned claim commit ${_orphan:0:12} after the read-back failure" >> "$L.log"
           else
             echo "[merge $PR] landing claim: could not release the orphaned commit ${_orphan:0:12} — the EXIT trap will retry" >> "$L.log"
           fi
         fi ;;
    esac
    # ⛔ FROM HERE ON `PR_OWN` IS AUTHORITATIVE, INCLUDING WHEN IT IS EMPTY. The trap's CLAIM_COMMIT
    # fallback exists only for the signal window ABOVE this line (see release_pr_claim_bounded); the
    # head claim below overwrites CLAIM_COMMIT, and without this mark a landing attempt that pushed
    # nothing would fence its release on the HEAD claim's commit.
    PR_RESOLVED=1
  else
    echo "[merge $PR] landing claim UNAVAILABLE: $_M1_MOD/claims.sh defines no claim_pr_acquire (it predates agent-infra#1952) — proceeding WITHOUT the per-PR exclusion, so a peer landing this PR at another head is NOT excluded. Re-provision $_M1_MOD/claims.sh (install.sh seeds it)" >> "$L.log"
  fi
  # The EXIT trap that releases the LANDING claim was widened ABOVE, before the acquire — see the
  # comment there. Any exit from here on (including the head-claim refusal below and every
  # refusal/park after it) runs it; nothing is installed at this point on purpose.
fi

if [ -n "${HEAD:-}" ] && [ -f "$_M1_MOD/claims.sh" ]; then
  # claims.sh and CLAIM_LEASE were resolved in the landing block above; nothing is re-sourced here.
  # ⛔ THE GUARD READS THE SAME HOME THE LANDING BLOCK SOURCED ($_M1_MOD, fresh-context review of
  # #3846, P1). Testing `$O/claims.sh` here while the landing block sourced the work-root copy made the
  # head claim silently SKIP on a state-dir instance — the module loaded, the guard said it was absent,
  # and `claim_acquire` never ran.
  claim_acquire "$REPO" "$PR" "$HEAD" "$CLAIM_LEASE" >/dev/null
  CROSS_RC=$?
  case "$CROSS_RC" in
    0) CROSS_OWN="$CLAIM_COMMIT"
       echo "[merge $PR] cross-box claim: $CLAIM_RESULT" >> "$L.log" ;;
    1) echo "[merge $PR] cross-box claim REFUSED: $CLAIM_RESULT — another box owns head $HEAD; exiting" >> "$L.log"
       declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "cross-box-claim-refused"
       rm -f "$CLAIM"; exit 0 ;;
    *) echo "[merge $PR] cross-box claim UNAVAILABLE (rc=$CROSS_RC: $CLAIM_RESULT) — proceeding on the local lock alone" >> "$L.log"
       # P2 (2026-10-14 adversarial review): the CREATE path can SUCCEED on the remote and fail only
       # the read-back. claims.sh surfaces the commit it pushed; release it, fenced, so the PR is not
       # stalled fleet-wide until the lease expires (up to `CLAIM_LEASE` = REVIEW_TIMEOUT + _gw + 300;
       # 50 min at the defaults, longer on a box whose gate wait is raised) of every box
       # refusing to review it). CROSS_OWN stays set only when this fenced release FAILS, so the EXIT
       # trap retries it.
       if [ -n "${CLAIM_COMMIT:-}" ]; then
         CROSS_OWN="$CLAIM_COMMIT"
         if release_claim_bounded; then
           CROSS_OWN=""
           echo "[merge $PR] cross-box claim: released the orphaned claim commit ${CLAIM_COMMIT:0:12} after the read-back failure" >> "$L.log"
         else
           echo "[merge $PR] cross-box claim: could not release the orphaned commit ${CLAIM_COMMIT:0:12} — the EXIT trap will retry" >> "$L.log"
         fi
       fi ;;
  esac
fi
# agent-infra's TERM/INT handlers above only TERMINATE (the #1715 fix); each `exit` runs this
# EXIT trap, so the cross-box release folds in here rather than into a returning handler.
# ⛔ ORDER (P3, 2026-10-14 adversarial review): the release runs FIRST and is BOUNDED. The old trap
# did `rm -f "$CLAIM"` first and then an UNTIMED `claim_release` push — a black-holed connection hung
# the exit path for minutes with the local pid lock already gone, so the controller could spawn a
# second worker for the same PR. Release first, drop the lock last. Both claims are released here:
# the head claim that names what this worker reviewed, then the landing claim that names the PR
# (#1952), so the coarser ref — the one every box needs to see free — is the LAST to be dropped.
# ⛔ AND ONE MORE THING RUNS AT EXIT: the review attempt's TERMINAL RECORD (agent-infra#2971). A
# reviewer that spawns and then dies — killed at the cap, a TERM from the reaper, an exit that never
# reaches the verdict arm — used to leave NOTHING behind: no marker, no counter, no reason. To the
# controller that is indistinguishable from a reviewer that was never asked, so it re-dispatched, and
# the pass after that did the same (`merge-10213` spawned, log stops, no CLEAN and no ISSUES — the
# measured 2026-10-28 shape). `review_abandoned_record` writes the failed attempt and its reason
# instead. It is registered on the trap that always runs, and it is named before the claims are
# released so a hung release can never be what swallows it.
trap 'review_round_spend_at_exit; review_abandoned_record; release_claim_bounded; release_pr_claim_bounded; rm -f "$CLAIM"' EXIT
# ⛔ THE ROUND HOOK IS REGISTERED FIRST, AND THAT ORDER IS THE POINT (round 10 review, P1).
# `review_abandoned_record`'s real definition sits far below, so every exit that happens before it runs
# the `: `-stub on the next line — a TERM/OOM during `run_agent` (the measured `merge-10213` "the log
# simply stopped" shape) therefore records NOTHING. `review_round_spend_at_exit` is defined near the
# round block at the top of this file, precisely so it exists on that path, and it is placed FIRST so
# a failure inside the recorder can never swallow the round. ⚠️ STATED RESIDUAL, pre-existing and NOT
# introduced here: the same stub also makes the #2971 PER-HEAD recorder inert for a reaped review —
# tracked separately rather than widened into this change.
if ! declare -F review_abandoned_record >/dev/null 2>&1; then review_abandoned_record() { :; }; fi
# ⛔ THE TRAP'S HANDLER IS DEFINED AT ~995, THE TRAP AT ~472 — so EVERY `exit` above :995 fires the
# trap with `review_abandoned_record` UNDEFINED, printing "command not found" on a path that is
# otherwise clean (measured: the line still runs, the rest of the trap still runs and the status is
# preserved, so claims are still released and this is noise, not a bug). Stub it HERE, at the
# registration, so every early exit is quiet — not at the one block that used to exit early, which
# left :749 (unresolvable head), :757 (already parked) and the four RECORDER guards noisy. The real
# definition below simply replaces the stub. ⛔ KEEP IT INLINE (not at line start):
# pr-review-order.test.sh extracts the real function with `awk '/^review_abandoned_record\(\) \{/…'`,
# anchored at column 0, so a line-start stub would SHADOW the extraction and the suite would drive
# `:` instead of the recorder it exists to test.
if ! declare -F review_abandoned_record >/dev/null 2>&1; then review_abandoned_record() { :; }; fi

# ── the repo's merge authority (agent-infra#1764) ─────────────────────────────
# Resolved HERE, from branch protection, not assumed. On a repo that requires the review gate the
# chain below is exactly what it always was (wait for the gate, then squash). On a repo that does
# NOT require it, `gh pr merge` would land the PR on the required checks alone with no head-bound
# evidence — the bypass agent-infra's AGENTS.md forbids — so the repo's OWN rail is the authority.
# ⛔ resolve_required_checks, NOT a command substitution around it: `REQ="$(resolve_required_checks …)"`
# subshells the resolver and REQ_SOURCE cannot survive it (the log line below would print source=?).
resolve_required_checks "$OR"
MERGE_AUTHORITY="$(merge_authority "$REQ")"
# ⛔ THE REQUIRED SET IS RENDERED ONE NAME PER LINE IN THE LOG, VIA `names_render` (#4339): a
# space-joined `required=[$REQ]` made `secrets (gitleaks)` indistinguishable from two checks, and the
# log line is where an operator confirms what contract this worker merged on.
echo "[merge $PR] repo-authority: required=[$(names_render "$REQ")] source=${REQ_SOURCE:-?} authority=$MERGE_AUTHORITY" >> "$L.log"

# ⛔ AUTHORITY-UNKNOWN REFUSAL (review P1, round 2). The CONTROLLER's AUTHORITY_UNKNOWN guard
# covers only its own sweep — this script is ALSO invoked directly by chain-merge.sh and
# fix-one.sh, and a worker whose OWN protection read failed fell back to FALLBACK_REQ (gate
# authority, because the fallback carries the gate name) and could reach the raw merge below on a
# rail repo whose gate row happened to read green — and always burned a full fresh-context
# reviewer first. The guard therefore lives HERE, at the point of consequence: EVERY ingress is
# covered, whatever spawned it. A controller-spawned `merge-<PR>` worker IS handed a frozen
# contract: its spawn carries REQ/REVIEW_GATE, which arrive here as REQ_OVERRIDE and short-circuit
# the read below — one resolution, one authority, so the worker cannot disagree with the controller
# that classified the PR. The `chain-<N>` and `fix-one.sh` ingresses are the ones that are NOT
# handed one and re-read branch protection themselves, and a chain worker can wait up to 90 minutes
# after that read; a fresh read that refuses beats a stale one that merges.
# ⛔ ALLOW-LIST POLARITY (round-11 review, P2). This guard used to be a DENY list — `-z REQ`,
# `= unknown`, `fallback`-with-no-override — so ANY value that was not one of those fell through to
# the rail-only test below and then into the review path, which ends in a raw `gh pr merge`. An
# authority the worker does not recognise must refuse exactly like `unknown` (the same polarity the
# controller's GREEN arm now uses).
if [ -z "${REQ:-}" ] \
   || { [ "$MERGE_AUTHORITY" != "gate" ] && [ "$MERGE_AUTHORITY" != "rail" ]; } \
   || { [ "${REQ_SOURCE:-}" = "fallback" ] && [ -z "${REQ_OVERRIDE:-}" ]; }; then
  # ⛔ round-12 review, P3: this named ONE cause (an unreadable protection read) for ALL the
  # refusal causes, so the allow-list refusal — reached with a READABLE contract and a valid
  # override — told the operator to chase a gh fault that did not exist, and the line contradicted
  # its own REQ_SOURCE. Name the actual cause.
  _wr=""
  if [ -z "${REQ:-}" ]; then _wr="REQ is EMPTY"; fi
  if [ "$MERGE_AUTHORITY" != "gate" ] && [ "$MERGE_AUTHORITY" != "rail" ]; then
    _wr="${_wr:+$_wr; }the merge authority is '${MERGE_AUTHORITY:-<unset>}' (neither gate nor rail)"
  fi
  if [ "${REQ_SOURCE:-}" = "fallback" ] && [ -z "${REQ_OVERRIDE:-}" ]; then
    _wr="${_wr:+$_wr; }branch protection was UNREADABLE (REQ_SOURCE=fallback) and no override was supplied"
  fi
  echo "[merge $PR] REFUSED: the merge contract is UNKNOWN — ${_wr:-no cause recorded}. This worker merges nothing (agent-infra#1764)." >> "$L.log"
  exit 5
fi

# record_at_head — true iff the LOCAL review store already holds a record for this PR at this head.
#
# The store (`~/.pi/agent/reviews/`, written by record-review.sh, read by
# extensions/review-enforcer) is the one head-bound artifact this box owns that the PR itself
# cannot rewrite — a record is a FILE with a `head_sha`, not prose in a body. Rail mode uses it to
# decide whether evidence has to be minted before the rail may run (agent-infra#1825).
#
# ⛔ CHECK EVERY CANDIDATE, NOT THE FIRST THAT EXISTS. The producer writes a REPO-QUALIFIED file
# (`<owner>-<repo>-<pr>.json`) and keeps the legacy `<pr>.json` until a qualified record for the
# same repo migrates it; reading only the first existing name would let a stale legacy record
# beside a fresh qualified one read as "no evidence" (the trap atomic-land.sh's carry guard
# documents). A record whose head cannot be read is NOT evidence — it simply fails to match.
record_at_head() {
  local dir="$HOME/.pi/agent/reviews" f sha
  [ -n "${OR:-}" ] && [ -n "${PR:-}" ] && [ -n "${HEAD:-}" ] || return 1
  for f in "$dir/${OR%/*}-${OR#*/}-$PR.json" "$dir/$PR.json"; do
    [ -f "$f" ] || continue
    sha="$(sed -n 's/.*"head_sha":"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | command head -1)"
    [ -n "$sha" ] && [ "$sha" = "$HEAD" ] && return 0
  done
  return 1
}

# ── the record STORE, read the way the CONTROLLER reads it (agent-infra#2872) ───────────────────
# `record_at_head` answers ONE question (is there a record at this head). Deciding whether a review
# is still OWED needs two more, and both must answer from the SAME candidate list — a second
# definition of "the record" is the divergence record-review.sh's own `--check-carry` refuses.
review_record_file_for_pr() { # -> the record FILE for this PR, whatever head it names (qualified
                              #    first, then legacy: a CARRIED record is at an OLDER head by
                              #    definition, so this one must NOT filter on the head)
  local dir="$HOME/.pi/agent/reviews" f
  [ -n "${OR:-}" ] && [ -n "${PR:-}" ] || return 1
  for f in "$dir/${OR%/*}-${OR#*/}-$PR.json" "$dir/$PR.json"; do
    [ -f "$f" ] || continue
    printf '%s\n' "$f"; return 0
  done
  return 1
}
review_record_file_at_head() { # -> the record FILE bound to THIS head, else nothing
  local dir="$HOME/.pi/agent/reviews" f sha
  [ -n "${OR:-}" ] && [ -n "${PR:-}" ] && [ -n "${HEAD:-}" ] || return 1
  for f in "$dir/${OR%/*}-${OR#*/}-$PR.json" "$dir/$PR.json"; do
    [ -f "$f" ] || continue
    sha="$(sed -n 's/.*"head_sha":"\([^"]*\)".*/\1/p' "$f" 2>/dev/null | command head -1)"
    [ -n "$sha" ] && [ "$sha" = "$HEAD" ] || continue
    printf '%s\n' "$f"; return 0
  done
  return 1
}
review_verdict_of() { # review_verdict_of <record-file> -> its verdict token (the record's own —
                      #    nothing in this file may INVENT a verdict, because a carry re-mints
                      #    exactly the claim the reviewer made and no stronger one)
  [ -f "${1:-}" ] || return 1
  sed -n 's/.*"verdict":"\([a-z-]*\)".*/\1/p' "$1" 2>/dev/null | command head -1
}
review_head_of() { # review_head_of <record-file> -> the head that record NAMES (the head a REVIEWER
                   #    read). A carry re-mint must name THIS one, never the live head: see
                   #    `_cc_rerecord` for why the difference decides whether the call re-binds the
                   #    verdict or is refused outright.
  [ -f "${1:-}" ] || return 1
  sed -n 's/.*"head_sha":"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | command head -1
}
# review_clean_at_head — "a review already happened at this head", the predicate the CONTROLLER
# uses for the same question (`orch-loop.sh::review_disp_decide`, its AT-HEAD arm): a record whose
# `head_sha` is THIS head AND whose verdict is clean. Reused rather than re-derived, so the worker
# and the dispatcher can never disagree about whether this head has evidence.
# ⛔ IT IS NARROWER THAN THE CONTROLLER'S, ON PURPOSE AND IN ONE DIRECTION (fail-closed). The
# controller accepts the whole clean family (`"verdict":"clean` matches clean-micro/clean-low too);
# THIS function requires the full `clean` tier, because the merge path's own signed-marker guard
# (~:1280) matches the marker text `verdict=clean @ <live head>` and nothing else — a clean-micro
# record would take the no-review path here and then PARK at that guard, which is a regression
# against paying for a review. Shallow-tier records therefore fall through to today's behaviour
# (a paid review that records `clean`). Named residual, not an accident.
review_clean_at_head() {
  local f
  f="$(review_record_file_at_head)" || return 1
  case "$(review_verdict_of "$f")" in
    clean) return 0 ;;
  esac
  return 1
}

# Recheck issue scope immediately before either harness merge path. A target
# edit or a new diagnosis comment does not change the Git head or re-arm CI.
closure_proof_for_merge() {
  local proof="$SELF/../lib/closure-proof.py" body record
  if [ ! -f "$proof" ]; then proof="$HOME/.pi/agent/scripts/lib/closure-proof.py"; fi
  if [ ! -f "$proof" ] && [ -n "${AGENT_INFRA_PATH:-}" ]; then
    proof="$AGENT_INFRA_PATH/scripts/lib/closure-proof.py"
  fi
  if [ ! -f "$proof" ]; then
    echo "[merge $PR] REFUSED: closure proof validator unavailable." >> "$L.log"
    return 1
  fi
  body="$(gh pr view "$PR" --repo "$OR" --json body --jq '.body // ""')" || return 1
  record="$(review_record_file_for_pr)" || record=""
  python3 "$proof" check --pr-body-proof --body-file /dev/fd/3 --record "$record" \
    --repo "$OR" --pr "$PR" --head "$HEAD" 3<<<"$body" >> "$L.log" 2>&1
}

# rail_attempt — hand this PR to the repo's OWN rail, with a retry budget keyed on the HEAD.
#
# A rail refusal is head-specific (it blocks on THIS tree), so a later push re-arms it; the SAME
# head is retried at most RAIL_TRIES times so a permanently blocked PR is not re-analysed every
# cycle — the API burn #1764 reports. At the cap the head is PARKED, which the sweep already
# honours (`parked-$PR` == the current head).
# ⚠️ review round 5 — P1: `RAIL_TRIES` must be DEFAULTED, not merely tested. The guard below
# only assigns it in the INVALID branch, so with the variable unset (the production default:
# nothing in install.sh, the launchd plist, the README or a cell keys.env sets it) the cap
# comparison expanded it bare under `set -u` and the worker died `unbound variable` BEFORE
# `bash "$RAIL"` was ever reached — rail mode was dead on arrival, no agent-infra PR could
# drain, the retry cap could never park, and the sweep re-spawned a worker every cycle. That
# is #1764's own deadlock, reintroduced on the new path. The default is assigned HERE so every
# later expansion is safe.
# ⛔ `exit`, not `return`, is deliberate: every caller's NEXT act is to end the worker, and the
# pre-refactor code exited on exactly these paths. A `return` would let a caller fall through to
# the review path AFTER the rail was invoked, paying for a review of a head that already merged.
rail_attempt() {
  local closure_rc=0
  closure_proof_for_merge || closure_rc=$?
  if [ "$closure_rc" -eq 5 ] && [ "${1:-}" = allow-review ]; then
    return 5
  fi
  if [ "$closure_rc" -ne 0 ]; then
    echo "[merge $PR] REFUSED: closure proof did not validate. See $L.log." >&2
    exit 4
  fi
  RAIL_TRIES="${RAIL_TRIES:-3}"
  if ! is_limit "$RAIL_TRIES"; then
    echo "[merge $PR] RAIL_TRIES='$RAIL_TRIES' is not an integer in range — using 3" >> "$L.log"
    RAIL_TRIES=3
  fi
  local RC_F="$O/state/railcount-$PR" RC_H="" RC_N=0
  if [ -f "$RC_F" ]; then read -r RC_H RC_N < "$RC_F" 2>/dev/null || true; fi
  # is_limit, not is_num (review P2, round 1): the value feeds `[ -ge ]` and `$(( + 1 ))`, so a
  # huge digit string must be rejected here, exactly like RAIL_TRIES/REVIEW_TIMEOUT above —
  # `[ 99999999999999999999 -ge 3 ]` errors FALSE on bash 3.2 and the cap is silently missed.
  is_limit "${RC_N:-}" || RC_N=0
  # A head we have not seen before resets the count — the retry budget belongs to the HEAD.
  [ "${RC_H:-}" = "${HEAD:-}" ] || RC_N=0
  if [ "$RC_N" -ge "$RAIL_TRIES" ]; then
    printf '%s %s\n' "${HEAD:-}" "$RC_N" > "$RC_F"
    # Write the park UNCONDITIONALLY (review P1, round 1): the guarded write left a park from a
    # PREVIOUS head in place forever. A new head then reached the cap, saw the stale file, never
    # recorded itself, and exit 0'd — and the sweep (which honours a park only when its CONTENT
    # matches the current head) re-spawned a rail worker every cycle forever, the exact burn the
    # cap exists to close. The LOG line stays novel-only (per head) so the log does not repeat.
    if [ "$(cat "$O/state/parked-$PR" 2>/dev/null)" != "${HEAD:-}" ]; then
      echo "[merge $PR] PARKED — the rail refused $RC_N time(s) at head=${HEAD:-?}; a new push re-arms it" >> "$L.log"
    fi
    _m1_sp_c=""
    _m1_self_dir="$(python3 -c 'import os,sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"
    for _c in "${O:-}/surface_policy.py" "${_M1_MOD:-}/surface_policy.py" "${_m1_self_dir:-}/surface_policy.py"; do
      if [ -n "$_c" ] && [ -f "$_c" ]; then _m1_sp_c="$_c"; break; fi
    done
    if [ -n "$_m1_sp_c" ] && [ -n "${HEAD:-}" ]; then
      python3 "$_m1_sp_c" park-write --state-dir "$O/state" --pr "$PR" --head "$HEAD" \
        --reason "rail refused $RC_N time(s) at head=$HEAD" --origin harness \
        --preserve-human --preserve-existing-reason >/dev/null 2>&1 || true
    else
      echo "${HEAD:-}" > "$O/state/parked-$PR"
      [ -s "$O/state/parkreason-$PR" ] || [ -z "${HEAD:-}" ] || printf '%s %s\n' "$HEAD" 'harness' > "$O/state/parkorigin-$PR" 2>/dev/null || true
    fi
    exit 0
  fi
  RC_N=$((RC_N + 1)); printf '%s %s\n' "${HEAD:-}" "$RC_N" > "$RC_F"
  # [railrefusal:begin] (extracted and DRIVEN by red-fixer.test.sh — keep the markers)
  # ⛔ THE RAIL'S OWN WORDS ARE CAPTURED, NOT JUST ITS EXIT CODE (agent-infra — the week the fleet
  # sat on red PRs). This is the ONE place that runs the rail, on EVERY ingress (the controller's
  # `merge-<PR>`, `fix-one.sh`, `chain-merge.sh`), so it is the only place a refusal can be recorded
  # once and seen by all of them. Without the record the controller can only see the CHECK classes,
  # and a refusal the rail makes beyond this repo's required set is invisible there: measured
  # 2026-10-20, 13 rails "running", 0 agent lanes, `merged` flat for a week.
  #
  # ⛔ AN OFFSET, NOT A PIPELINE. The rail's stderr must keep going to $L.log LIVE (an operator reads
  # it while a rail runs 20+ minutes), so it is not captured through `tee`/`$( )`. The byte offset is
  # taken first and the bytes PAST it are the refusal of THIS attempt — the log is append-only and
  # already holds earlier attempts' and earlier heads' words, which must not be re-classified as
  # this one's.
  _rf_off="$(wc -c < "$L.log" 2>/dev/null | tr -d ' ')"
  is_num "${_rf_off:-}" || _rf_off=0
  # ── THE HOLD-PROOF AT THE ACTION SITE (agent-infra#2867) ──
  # The claim registry fences dispatch, not action: the rail (`admin-merge.sh`) merges with
  # `--admin`, and nothing at the merge site verified that the lane that reached it still holds
  # the claim for this PR at this head. So a dead harness whose claim was pruned — or a stale
  # actor whose token a peer superseded — would still run the merge. The claim commit this worker
  # pushed (CROSS_OWN, the fencing token) and the harness's claims.sh travel into the rail's
  # environment; the rail refuses the merge unless `claim_action_proof` holds. An EMPTY token is
  # deliberate: a lane that reached the rail without a head claim cannot prove ownership, and the
  # rail refuses it (the merge is the one operation that cannot tolerate at-least-once, #1908).
  # ⛔ The token is the HEAD claim's commit, not the landing claim's: the head key is the one that
  # binds evidence to the sha being merged (the landing `pr-<N>` key carries no head).
  # ⛔ NO COMMENT MAY SIT INSIDE THE `\`-CONTINUED ELEMENT LIST BELOW (agent-infra#2095 review, P0).
  # Bash ends the continued command list at an unescaped newline after a line that is ENTIRELY a
  # comment, and the element that line follows is then DISCARDED — so a comment placed after
  # `CLAIM_ACTION_HEAD_TOKEN=… \` silently swallows that assignment while the elements below it
  # still arrive. MEASURED on the extracted block with a stub `$RAIL` that echoes its env:
  #   with a comment inside the list → `head_token=[<UNSET>] claims_sh=[…] repo=[…]`
  #   with the comment moved above       → `head_token=[deadbeefcafe] claims_sh=[…] repo=[…]`
  # `CLAIM_ACTION_CLAIMS_SH` surviving is what makes this invisible: it enters the rail's
  # `if [ -n "${CLAIM_ACTION_CLAIMS_SH:-}" ]` gate and then `admin-merge.sh:11738` refuses EVERY
  # merge with `REFUSED [hold-proof] … reason=no-token` — a total outage of the only merge path,
  # on all three ingresses, reported as a claims fault. `test-gates.sh` L11 pins the token's
  # arrival for this reason — L7 pins the LANDING block, which stops above this invocation.
  # ⛔ `${_M1_MOD:-$O}` IS SELF-SUFFICIENT ON PURPOSE: this block is EXTRACTED and DRIVEN by
  # `test-gates.sh` from a range that starts far below `_M1_MOD`'s assignment, so a bare
  # `$_M1_MOD` is unbound there — under `set -u` the subshell dies at the expansion and the `if`
  # silently takes the "rail FAILED" branch, i.e. the rail is never invoked at all.
  if ( cd "$REPO" && \
       CLAIM_ACTION_HEAD_TOKEN="${CROSS_OWN:-}" \
       CLAIM_ACTION_CLAIMS_SH="${_M1_MOD:-$O}/claims.sh" \
       CLAIM_ACTION_REPO="$REPO" \
       bash "$RAIL" "$PR" --repo "$OR" -- --squash ) >> "$L.log" 2>&1; then
    echo "[merge $PR] MERGED via the rail (attempt $RC_N) $(date)" >> "$L.log"
    touch "$O/state/merged-$PR.done"
    # A refusal for an older head must not outlive the merge that superseded it.
    rail_refusal_clear "$O" "$PR" 2>/dev/null || true
    rm -f "$O/state/redfix-$PR" 2>/dev/null || true
    rm -f "$O/state/fixgate-$PR-"* "$O/state/transportrefund-$PR-"* "$O/state/revbail-$PR-"* "$O/state/revtransportrefund-$PR-"* 2>/dev/null || true
  else
    echo "[merge $PR] rail refused (attempt $RC_N/$RAIL_TRIES) at head=${HEAD:-?} — the sweep retries this head until the cap, then PARK" >> "$L.log"
    # ⛔ NO `/dev/null` FALLBACK (review P2, 2026-10-21). The first draft fell back to feeding the
    # classifier `/dev/null` and then ran `rm -f "$_rf_txt"` unconditionally — which DELETES /dev/null
    # on a box whose worker runs as root, breaking every redirect on that machine. If the attempt's
    # text cannot be staged there is nothing to classify, so the record is skipped and SAID.
    _rf_txt="$O/state/.rail-attempt-$PR"; _rf_ok=1
    : > "$_rf_txt" 2>/dev/null || _rf_ok=0
    if [ "$_rf_ok" = "1" ]; then
      tail -c "+$(( _rf_off + 1 ))" "$L.log" > "$_rf_txt" 2>/dev/null || _rf_ok=0
    fi
    # The audited override is read from the ENVIRONMENT THIS RAIL RAN IN, not from the log: the rail
    # never mentions that it was set, and the shim consumes it at the merge call.
    _rf_ovr=0; [ -n "${AGENT_ADMIN_MERGE_OVERRIDE:-}" ] && _rf_ovr=1
    _rf_cls=""
    if [ "$_rf_ok" = "1" ] && command -v rail_refusal_record >/dev/null 2>&1; then
      # ⛔ THE STATUS IS THE WRITE'S (review P2). `rail_refusal_record` returns non-zero when it could
      # NOT write, so this log line can never claim a record the controller will not find.
      _rf_cls="$(rail_refusal_record "$O" "$PR" "${HEAD:-}" "$RC_N" "$_rf_txt" "$_rf_ovr" 2>/dev/null)" || _rf_cls=""
    fi
    if [ -n "${_rf_cls:-}" ]; then
      echo "[merge $PR] refusal recorded: class=$_rf_cls head=${HEAD:-?} attempt=$RC_N override=$_rf_ovr — $(rail_refusal_field "$O" "$PR" reason 2>/dev/null)" >> "$L.log"
    else
      # ⛔ A RECORD THAT CANNOT BE WRITTEN IS SAID, NOT SWALLOWED. The controller's red-fixer role
      # reads this record; without it the refusal produces no work — the exact stall this exists to
      # end — so the degraded box must say so loudly, in the log an operator reads.
      echo "[merge $PR] ⚠️ REFUSAL NOT RECORDED — rail-refusal.sh is missing/unusable in \$O, or \$O/state is unwritable, so NO red-fixer can see this refusal (re-seed: bash scripts/orchestrator-harness/deploy-harness.sh --repo . --o \"$O\"; free space). The rail's words are above." >> "$L.log"
    fi
    # Removed unconditionally: the `/dev/null` fallback that made this unsafe is gone, and a staged
    # temp left behind on the `tail`-failed path is one file per PR, forever (review P3, cycle 4).
    rm -f "$_rf_txt" 2>/dev/null || true
  fi
  # [railrefusal:end]
  exit 0
}

# ── THE MANDATORY LANE REPORT (#2977) — the evidence half of the gate substitution ──────────────
# ⛔ IT RUNS HERE, BEFORE THE RAIL SHORT-CIRCUIT, because the short-circuit is the MERGE: a check placed
# after `record_at_head` would skip every rail repo's merges — i.e. exactly the repos where a lane's own
# report is the only evidence there is.
# ⛔ IT DOES NOT `park`. A park is keyed to the HEAD, and the remedy for a stale/absent report costs NO
# PUSH (re-run the suites at this head and re-write the report) — so parking would make the lane's own
# re-run read `exit 5` (already parked at this head) and deadlock it into a hand-off. `exit 9` is
# re-entrant by construction: the same head re-checks, and passes once the report is fixed.
# ⛔ 5 AND 6 ARE ABSTENTIONS AND ARE LOGGED, NEVER SILENT: `5` = the repo ships no writer for this report
# (no report of this format can exist there), `6` = no worktree for this branch on this box (the lane's
# evidence is not reachable from here — measured: 13 of 13 open tortoise PRs had no worktree on the hub).
# Refusing on either would stop every cross-box merge in the fleet; treating either as green would be the
# false PASS this issue exists to close. `7` (a report that exists but cannot be VERIFIED) DOES refuse:
# an unreadable verification is not a pass.
_lrg_rc=0; _lrg_out=""
# #4919: never spend a review (or a lane-report check) on a PR that is already terminal.
PR_STATE_RAW="$(gh pr view "$PR" --repo "$OR" --json state --jq .state 2>/dev/null)"; PR_STATE_RC=$?
PR_STATE="$(printf '%s' "$PR_STATE_RAW" | tr 'a-z' 'A-Z')"
case "$PR_STATE" in
  MERGED|CLOSED)
    declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "pr-terminal:$PR_STATE"
    echo "[merge $PR] PR state is $PR_STATE at head=${HEAD:-?} — nothing to review or merge (agent-infra#4919)" >> "$L.log"
    exit 0 ;;
  OPEN) : ;;
  *)
    echo "[merge $PR] PR state read failed or unrecognised (rc=$PR_STATE_RC value='${PR_STATE:-<empty>}') at head=${HEAD:-?} — cannot rule out terminal state; continuing to the ordinary path" >> "$L.log" ;;
esac

# ⛔ GATE ONLY ON A HEAD THE GATE CAN BIND (fresh review, P2). `HEAD` here comes from a SWALLOWED API
# read (`:615`), so one rate-limit/network blip leaves it empty or malformed — and the file already has
# the arm for that state further below (`park "could not resolve PR #$PR head …" ; exit 3`), which is
# now DOWNSTREAM of this block. Gating first relabelled a transient read failure as a LANE REPORT fault:
# exit 9 → `chain_verdict_from_log` → FIX_REQUIRED, telling the lane to re-run its suites and repair a
# consumer, with no `parked-<PR>` written (defeating the #1717 mechanism). The other carrier already
# applies this principle (lane-merge.sh skips the gate on an empty branch so the actionable refusal is
# not outranked). A head the gate cannot bind is not a report defect.
# ⛔ 40 HEX CHARACTERS, NOT 40 CHARACTERS (fresh review, P2). The guard decides "is this a report state
# or a gh state"; a 40-char non-sha would still be handed to the gate and relabelled as a report fault —
# the exact misclassification this guard removes. This is the same shape test `head_ok` uses below, so
# the file has ONE definition of a bindable head.
_lrg_head_bindable=0
case "${HEAD:-}" in
  ''|*[!0-9a-f]*) : ;;
  *) [ "${#HEAD}" -eq 40 ] && _lrg_head_bindable=1 ;;
esac
if [ "$_lrg_head_bindable" = 1 ]; then
_lrg_out="$(lane_report_gate "$REPO" "$BR" "${HEAD:-}" 2>&1)" || _lrg_rc=$?
[ -n "$_lrg_out" ] && echo "[merge $PR] $_lrg_out" >> "$L.log"
case "$_lrg_rc" in
  0)  : ;;
  5|6) echo "[merge $PR] LANE REPORT NOT ENFORCED (rc=$_lrg_rc) — an ABSTENTION, not a green: the mandatory lane report (#2977) was not verified for this merge" >> "$L.log" ;;
  *)  echo "[merge $PR] LANE REPORT REFUSED (rc=$_lrg_rc) at head=${HEAD:-?} — refusing to merge on a lane report that does not support this tree (#2977). No review was bought and nothing was merged." >> "$L.log"
      { lane_report_remedy "$_lrg_rc" 2>/dev/null || true; } >> "$L.log"
      echo "[merge $PR] LANE REPORT REFUSED (rc=$_lrg_rc): $(printf '%s' "$_lrg_out" | tail -1)" >&2
      exit 9 ;;
esac
fi

if [ "$MERGE_AUTHORITY" = "rail" ]; then
  # RAIL MODE — the rail is the MERGE authority, and since agent-infra#1825 it is no longer an
  # excuse to skip the REVIEW authority.
  #
  # ⛔ THE SKIP USED TO REST ON A FALSE PREMISE, and the premise is quoted here so it cannot be
  # reinstated as if it were reasoning: "a review comment / signed record marker is the TORTOISE
  # contract and is consumed by nothing on this repo, so minting one would only edit a PR body for
  # no gate". Something on this repo consumes it: `pipeline-compliance` check (c) — the ONLY
  # required check here — reads exactly that record marker, bound to this PR at this head. So on
  # the skip, every agent-infra PR reached that required check with NO artifact and could only go
  # green by TYPING a phrase into the body (the defect #1825 files), which is why lanes reported
  # the process as "simultaneously satisfiable by prose and never satisfiable by the harness that
  # owns the dispatch".
  #
  # The rule now:
  #   * evidence ALREADY at this head (a head-bound record in the store) → go straight to the rail.
  #     Unchanged behaviour and no second review: this is the normal case, because the lane's own
  #     review pass records one.
  #   * NO evidence at this head → do NOT merge blind. Fall through to the review path below and
  #     hand the merge back to the rail at step 4, so a rail repo gets the same head-bound
  #     evidence a gate repo gets.
  # ⛔ A MISSING RAIL REFUSES. It never degrades to `gh pr merge`: that is the bypass this branch
  # exists to prevent, and a silent downgrade is exactly how a guard becomes decorative.
  RAIL="$REPO/scripts/admin-merge.sh"
  if [ ! -f "$RAIL" ]; then
    echo "[merge $PR] REFUSED: merge authority for $OR is its rail, but $RAIL does not exist — refusing to fall back to a raw gh pr merge (agent-infra#1764)" >> "$L.log"
    exit 6
  fi
  # ⛔ REFUSE ON AN EMPTY HEAD (review round 6, P2). The retry budget is HEAD-KEYED, so without a
  # head it cannot be kept: `printf '%s %s' "" "$RC_N"` writes " 1", `read -r RC_H RC_N` strips the
  # leading blank (RC_H=1, RC_N=""), `is_limit ""` fails and RC_N resets to 0 on EVERY pass — the
  # cap is unreachable, no park is ever written, and the sweep re-runs the rail every cycle: the
  # per-cycle API burn RAIL_TRIES exists to close. A transient head-read failure is retried next
  # cycle, which is the fail-closed direction. Checked BEFORE the evidence test: evidence is keyed
  # on the head too, so without one there is nothing to look up.
  if [ -z "${HEAD:-}" ]; then
    echo "[merge $PR] REFUSED: the PR head could not be read (empty) — a head-keyed retry budget cannot be kept without it, and an un-keyed rail retry is the per-cycle API burn RAIL_TRIES exists to close" >> "$L.log"
    exit 7
  fi
  if record_at_head; then
    rail_attempt allow-review
    CLOSURE_REVIEW_REQUIRED=1
  fi
  # NO EVIDENCE AT THIS HEAD (agent-infra#1825): fall through to the review path below, which posts
  # the review comment, records the verdict at this head and re-triggers `pipeline-compliance` via
  # the body edit — and then hands the merge back to the rail at step 4. MERGE_VIA is what step 4
  # reads; it is set here and nowhere else, so a gate repo can never reach the rail by accident.
  echo "[merge $PR] rail mode: NO head-bound review record at head=$HEAD — running the review path so the required check (c) has an artifact, then handing the merge to the rail (agent-infra#1825)" >> "$L.log"
  MERGE_VIA=rail
fi

# ── 0) terminal state and the record dependency — BEFORE the paid review (#1717) ──────────────
# `park` records the terminal state at the head that was reviewed. It is deliberately the SAME
# marker the controller's own park paths write (`parked-<PR>` = the head, so a new push re-arms),
# plus a `parkreason-<PR>` that names WHY — the controller cannot say why, and "PARKED" with no
# reason is a state nobody can act on.
park() { # park <reason…>
  local why="$*"
  local landed=1
  local _sp_p="" _sp_dir="" _sp_c=""
  _sp_dir="$(python3 -c 'import os,sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"
  for _sp_c in "${O:-}/surface_policy.py" "${_M1_MOD:-}/surface_policy.py" "${_sp_dir:-}/surface_policy.py"; do
    if [ -n "$_sp_c" ] && [ -f "$_sp_c" ]; then _sp_p="$_sp_c"; break; fi
  done
  if [ -n "${HEAD:-}" ]; then
    # Keep literal parkorigin- marker visible for extraction test (pr-dispatch.test.sh:1187).
    if [ -n "$_sp_p" ]; then
      if ! python3 "$_sp_p" park-write --state-dir "$O/state" --pr "$PR" --head "$HEAD" \
           --reason "$why" --origin harness --preserve-human >/dev/null 2>&1; then
        echo "[merge $PR] WARN: the park files could NOT be written in full at head=$HEAD ($O/state/parkreason-$PR, parkorigin-$PR, parked-$PR) — NO park was landed" >> "$L.log"
        landed=0
      fi
    elif ! python3 -c '
import fcntl, os, stat, sys
sd, pr, head, reason = sys.argv[1:5]
if not pr.isdigit() or int(pr) <= 0 or not reason.strip() or not head or any(c.isspace() for c in head):
    sys.exit(2)
os.makedirs(sd, exist_ok=True)
def snap(p):
    try:
        st = os.lstat(p)
        if not stat.S_ISREG(st.st_mode): return ("other", b"", 0o644)
        with open(p, "rb") as f: return ("reg", f.read(), stat.S_IMODE(st.st_mode))
    except FileNotFoundError:
        return ("missing", b"", 0o644)
def wr(p, data):
    fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0), 0o644)
    try:
        mv = memoryview(data); off = 0
        while off < len(mv):
            w = os.write(fd, mv[off:])
            if w <= 0: raise OSError("short write")
            off += w
    finally:
        os.close(fd)
def restore(snaps):
    for p, k, b, m in snaps:
        if k == "reg":
            try: wr(p, b); os.chmod(p, m)
            except OSError: pass
        elif k == "missing":
            try: os.unlink(p)
            except OSError: pass
rp = os.path.join(sd, "parkreason-" + pr)
op = os.path.join(sd, "parkorigin-" + pr)
pp = os.path.join(sd, "parked-" + pr)
lfd = os.open(os.path.join(sd, ".park-" + pr + ".lock"), os.O_RDWR | os.O_CREAT, 0o644)
try:
    fcntl.flock(lfd, fcntl.LOCK_EX)
    sr, so, sp = snap(rp), snap(op), snap(pp)
    cp = sp[1].decode("utf-8", "replace").strip() if sp[0] == "reg" else ""
    co = so[1].decode("utf-8", "replace").strip() if so[0] == "reg" else ""
    if cp == head and co == head + " human":
        sys.exit(0)
    snaps = ((rp, sr[0], sr[1], sr[2]), (op, so[0], so[1], so[2]), (pp, sp[0], sp[1], sp[2]))
    try:
        wr(rp, (reason + "\n").encode("utf-8"))
        wr(op, (head + " harness\n").encode("utf-8"))
        wr(pp, (head + "\n").encode("utf-8"))
    except BaseException:
        restore(snaps)
        raise
finally:
    os.close(lfd)
' "$O/state" "$PR" "$HEAD" "$why" 2>/dev/null; then
      echo "[merge $PR] WARN: the park files could NOT be written in full at head=$HEAD ($O/state/parkreason-$PR, parkorigin-$PR, parked-$PR) — NO park was landed" >> "$L.log"
      landed=0
    fi
  elif [ ! -s "$O/state/parked-$PR" ]; then
    printf '%s\n' "$why" > "$O/state/parkreason-$PR" 2>/dev/null || true
  fi
  if [ "$landed" = "1" ]; then
    echo "[merge $PR] PARKED head=${HEAD:-?} — $why" >> "$L.log"
  else
    echo "[merge $PR] NOT-PARKED head=${HEAD:-?} — $why" >> "$L.log"
  fi
}

# ⛔ THE HEAD IS THE SAME CLASS OF PRE-REVIEW DEPENDENCY AS THE RECORDER (#1717). The `gh pr view`
# above swallows its own failure (2>/dev/null), so one transient API/network/rate-limit blip leaves
# HEAD empty — and the PRE-FIX flow still ran the WHOLE fresh-context review (up to REVIEW_TIMEOUT =
# 1800 s, PAID), only for record-review.sh to refuse an empty sha ("head_sha must be a full 40-char
# hex sha — refusing to record"). park() then could not write `parked-<PR>` AT ALL (there is no head
# to key it to, and the controller's guard requires a non-empty head too), so the controller saw no
# park at its HEAD_N, re-spawned a worker, and paid again every cycle — the exact unbounded paid
# loop #1717 removes. Refuse BEFORE the paid step, against the same 40-char hex shape
# record-review.sh enforces, and leave the actionable terminal reason.
head_ok=0
case "${HEAD:-}" in '' | *[!0-9a-f]*) head_ok=1 ;; esac
[ "${#HEAD}" -eq 40 ] || head_ok=1
if [ "$head_ok" -ne 0 ]; then
  park "could not resolve PR #$PR head (gh pr view returned '${HEAD:-<empty>}') — the record step needs a full 40-char hex sha, so a review paid for here could never be recorded or merged. Re-run once gh is reachable, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
  echo "[merge $PR] ABORT: unresolvable head '${HEAD:-<empty>}' — not paying for a review whose record step could never sign" >> "$L.log"
  exit 3
fi

# Honour the park HERE, not only in the controller. chain-<N> and fix-one.sh invoke this script
# directly, and the controller's parked guard is invisible to them; without this the park would
# hold only the path that was already fixed. Exit 5 = "refused, already parked at this head".
if [ -n "${HEAD:-}" ] && [ "$(cat "$O/state/parked-$PR" 2>/dev/null)" = "$HEAD" ]; then
  echo "[merge $PR] PARKED at head=$HEAD — refusing to re-review (reason: $(cat "$O/state/parkreason-$PR" 2>/dev/null)). A push re-arms it, or: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'" >> "$L.log"
  exit 5
fi

# ⛔ THE RECORD STEP IS THE ONLY MERGE PATH, AND IT USED TO BE PAID TO DISCOVER IT WAS MISSING
# (#1717). record-review.sh mints the signed marker ai-review-gate verifies; on a fresh cell the
# file is absent. The pre-fix flow ran the WHOLE fresh-context review (up to REVIEW_TIMEOUT = 1800 s,
# PAID) and only then failed — and its `exit 3` skipped the `*)` arm that writes the fixer marker,
# so the next cycle saw an unmarked FAILED:ai-review-gate and spawned another review. One paid
# review per cycle, forever. Refuse BEFORE the paid step, and leave the terminal marker.
# The probe must require a NON-EMPTY REGULAR FILE, not merely presence + executability: `[ -x ]` is
# true for a directory (the paid review is then bought, and the record step fails 126), and an EMPTY
# file is executable and exits 0 WITHOUT minting the marker — so nothing is parked and the loop
# re-pays, which is the #1717 loop one input over. Same shape cmd_check enforces.
RECORDER="$HOME/.pi/agent/scripts/record-review.sh"
if [ ! -e "$RECORDER" ]; then
  park "record-review.sh MISSING at $RECORDER — the record step cannot run, so this PR can never be signed or merged. Provision it (cp it into \$HOME/.pi/agent/scripts/ and chmod +x), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
  echo "[merge $PR] ABORT: $RECORDER missing — not paying for a review whose record step cannot run" >> "$L.log"
  exit 3
fi
if [ ! -f "$RECORDER" ]; then
  park "record-review.sh at $RECORDER is NOT A REGULAR FILE — merge-one.sh runs it directly, so a directory (or any other non-regular file) fails (126) after a PAID review. Remove it and re-provision (start, or cp into \$HOME/.pi/agent/scripts/ and chmod +x), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
  echo "[merge $PR] ABORT: $RECORDER not a regular file — not paying for a review whose record step cannot run" >> "$L.log"
  exit 3
fi
if [ ! -s "$RECORDER" ]; then
  park "record-review.sh at $RECORDER is EMPTY (0 bytes) — an empty file is executable and exits 0 WITHOUT minting the signed marker, so ai-review-gate can never go green and the loop would re-pay for a fresh review every cycle. Re-provision it (start, or cp into \$HOME/.pi/agent/scripts/ and chmod +x), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
  echo "[merge $PR] ABORT: $RECORDER is empty — not paying for a review whose record step cannot sign" >> "$L.log"
  exit 3
fi
if [ ! -x "$RECORDER" ]; then
  park "record-review.sh at $RECORDER is NOT EXECUTABLE — the record step would fail (126) after a PAID review. Fix: chmod +x '$RECORDER', then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
  echo "[merge $PR] ABORT: $RECORDER not executable — not paying for a review whose record step cannot run" >> "$L.log"
  exit 3
fi

# ── 0b) RECOVER BEFORE PAYING (agent-infra#2872 record recovery / #1377 carry rule) ──────────
# The record file is PER-BOX; the SIGNED marker in the PR body is the only copy of a verdict that
# travels with the PR. So a review minted on a cell reads as NO-RECORD on the box that merges, and
# the same review gets bought again. Both verbs below exist for this and were consumed by NOTHING:
# `--check-carry` (does my record still describe what would merge?) and `--recover-body` (rebuild a
# missing record from the signed marker, refusing an unverifiable one).
# Measured 2026-10-28: #10255 was clean at 3cccad7d0, the live diff was UNCHANGED (carry), and a
# fourth paid review was about to be ordered for a diff nobody had changed.
#
# ⛔⛔ WHAT THIS BLOCK MAY AND MAY NOT DECIDE (review of #3037, P0-1). It may skip exactly ONE step:
# the PAID fresh-context review. It may NOT end the worker. `exit 0` in this file means "this worker
# is done", and the two steps that actually LAND the PR live BELOW this block (step 3a's
# `rail_attempt`, step 4's `gh pr merge`). The first version exited 0 on both of its success arms,
# so a carried record skipped the review AND the merge, and the state was unchanged on exit:
#   · rail repo (agent-infra): nothing re-bound the record to the moved head, so `pipeline-
#     compliance` check (c) — which demands a marker at the CURRENT head — stayed red, the
#     controller spawned `merge-<PR>` again next cycle, got CARRY again, until REVIEW-CAP parked the
#     head with the false reason "the reviewer never produced a usable verdict at this head". No
#     reviewer was ever spawned: a cause that never happened, and a human sent at the wrong tool.
#   · gate repo: step 4 is the merge and it was skipped; `railcount`/`reviewdisp` bound nothing, so
#     the GREEN arm re-spawned the worker every cycle with a log line that read like success.
# The block therefore sets CC_OWED=1 and lets the run CONTINUE with LAST=CLEAN — the verdict the
# record itself states — so the ordinary merge path (marker verification, gate wait, rail, merge)
# runs unchanged. It never merges blind: the signed marker at this head is still verified below.
#
# ⛔ rc 0 IS NOT AN AUTHORIZATION — THE VERB'S OWN ANSWER IS (review of #3037, P1). `--check-carry`
# answers with rc 0 for `head` and `carry` and publishes the token as field 1 of stdout. Keying on rc
# alone made ANY recorder that answers 0 — a stub, a test replica, a box not yet re-provisioned, a
# wrapper that ignores unknown flags — read as "the record covers this head", which is how this
# block turned its own CI suite red and, in production, would end the worker on a recorder that does
# not implement the verb at all. So the token must ALSO be one this caller may act on, and the
# authorisation is finally re-checked against the STORE (`review_clean_at_head`), not against the
# recorder's word.
#
# ⛔ A HEAD-BOUND ANSWER IS NOT A CLEAN ONE (review of #3037, P1-2). `--check-carry` never looks at
# the verdict: a record saying `issues` bound to this head answers `head`/rc 0. Treating that as
# "no review is owed" converted the remedy for FINDINGS (the `needsfix-<PR>-<head>` marker that
# authorises a fixer) into silence, and the head then parked on the review cap. Only a clean record
# skips; any other verdict falls through to today's path, so the fixer marker is still written.
#
# ⛔ AND rc IS CARRIED, NOT COLLAPSED (review of #3037, P1-3). `3` unreadable / `5` nodigest / `6`
# carry-patch each come with the recorder's own remedy, and none of them is "buy a review". The
# pre-fix block tested `&& _cc_rc=0` and then logged `rc=$_cc2`, which is only ever 0 or 1 — so every
# non-zero answer was reported as "the diff changed" and as "no recoverable marker (or no signing
# key)", on states where a record DOES exist and no marker was ever looked at. The rc and the token
# are now logged verbatim and each arm runs its own remedy.
CC_OWED=0      # 1 = a CLEAN record already covers this head: the REVIEW is not owed (the MERGE is)
CC_RC=1        # the last `--check-carry` exit code, kept for the log line (never collapsed)
CC_TOKEN=""    # …and its answer (field 1 of stdout: head|carry|carry-patch|fresh|unreadable|…)
CC_VERDICT=""  # the record's OWN verdict, the only value a carry re-mint may use
CC_RE_RC=""    # the re-record's exit code, kept for the log line: "it did not work" without the
               # producer's own rc is the same collapsed-cause defect this review named (P1-3)
CC_RETRY_SECS="${CC_RETRY_SECS:-10}"
is_limit "$CC_RETRY_SECS" || CC_RETRY_SECS=10

# _cc_ask — one `--check-carry`, keeping BOTH the exit code and the answer. ⛔ stdout AND stderr are
# CAPTURED, not discarded: the token is the contract and the recorder's diagnosis is the only thing
# that tells an operator "the diff changed" from "gh was contended" from "this was a rebase".
_cc_ask() { # [_cc_ask [<recorded-diff> <recorded-head>]]
  # ⛔ STDOUT IS THE ANSWER; STDERR IS THE DIAGNOSIS, AND THEY MUST NOT SHARE A CAPTURE (fresh
  # review of #3037, P1). The producer writes its answer to STDOUT (`record-review.sh` printf at
  # :1955/:1972/:1986/:1991/:2000/:2010) and its diagnosis to STDERR — and on exactly the degraded
  # paths this block exists for it writes an STDERR line FIRST: the `ℹ️ #1398` local-digest notice
  # (:1596) and the `⚠️ #2982 could not compute this PR's diff hash` block (:1802-1826), both emitted
  # while reading the diff, long before the token. `2>&1` into one pipe makes line 1 the WARNING, so
  # `3:unreadable` became `3:⚠️ #2982 …` — an arm no `case` pattern matches — and every one of them
  # fell to the `*` arm and bought the 20-40 minute review this block removes. It also made the
  # DIFFREAD_TRIES bound inert in the one population it was added for. The two streams are captured
  # SEPARATELY and both are logged, so the diagnosis is not lost by fixing the token.
  local out err errf groups cc_ln
  errf="${TMPDIR:-/tmp}/merge-$PR-cc.$$"
  # ⛔ `RECORD_REVIEW_LOCAL_REPO` — NOT `LOCAL_DIFF_REPO` (agent-infra#4384). The recorder does
  # `LOCAL_DIFF_REPO="${RECORD_REVIEW_LOCAL_REPO:-.}"` at its own top level, so a caller that exports
  # `LOCAL_DIFF_REPO` is silently OVERWRITTEN and `code_identity_carry` then inspects whatever cwd this
  # worker has — which is not necessarily the PR's checkout. Its identity guard refuses a clone that is
  # not this repo, so the wrong cwd turns a comment-only carry into `fresh`, i.e. a paid re-review, with
  # no error to notice. Passing it defensively costs one env assignment and removes that class.
  if [ $# -ge 2 ]; then
    # #4919: a live PR marker supplies the record pair explicitly, so a stale per-box
    # record can never hide a clean attestation that is already bound to this head.
    out="$(RECORD_REVIEW_LOCAL_REPO="$REPO" "$RECORDER" --check-carry "$PR" "$OR" --recorded-diff "$1" --recorded-head "$2" 2>"$errf")"; CC_RC=$?
  else
    out="$(RECORD_REVIEW_LOCAL_REPO="$REPO" "$RECORDER" --check-carry "$PR" "$OR" 2>"$errf")"; CC_RC=$?
  fi
  err="$(cat "$errf" 2>/dev/null)"; rm -f "$errf" 2>/dev/null || true
  # ⛔ THE RED-GROUP LINES ARE KEPT WHOLE, NOT TRUNCATED (#3440 review, nit 5). Six messages in this
  # file promise the operator that the failing groups are "named in the check-carry stderr above / in
  # this log", but the log line below keeps only the first 800 bytes — so a large red set, or an
  # earlier diff-read warning, could push the one datum those messages promise out of the log. They
  # are extracted from the RAW stderr, because the newline flattening below makes line-wise
  # extraction impossible afterwards, with the same two markers check (c) relays.
  groups=""
  while IFS= read -r cc_ln; do
    case "$cc_ln" in
      *"Red group(s):"* | *"You are accepting:"*) groups="${groups}${groups:+; }${cc_ln}" ;;
    esac
  done <<< "$err"
  CC_TOKEN="${out%%$'\n'*}"; CC_TOKEN="${CC_TOKEN%%$'\t'*}"
  out="${out#*$'\n'}"
  # ⛔ NO PIPE (#841/#864: a producer into a quiet reader can take SIGPIPE and read as failure): the
  # newlines are flattened by parameter expansion, and the recorder's own diagnosis is what tells an
  # operator "the diff changed" from "gh was contended" from "this was a rebase".
  out="${out//$'\n'/ }"; err="${err//$'\n'/ }"
  [ -n "$out" ] && echo "[merge $PR] check-carry rc=$CC_RC token=[${CC_TOKEN:-<none>}] says: ${out:0:400}" >> "$L.log"
  [ -n "$err" ] && echo "[merge $PR] check-carry stderr: ${err:0:800}" >> "$L.log"
  # …and the groups, untruncated, so the promise the operator-facing messages make is honoured even
  # when the 800-byte window above cut them off.
  [ -n "$groups" ] && echo "[merge $PR] check-carry RED GROUPS (untruncated): $groups" >> "$L.log"
  # ⛔ A READABLE ANSWER BREAKS THE UNREADABLE STREAK (fresh review of #3037, P3-1). The cap in the
  # `3:unreadable` arm is head-keyed, so without this a box that recovered on cycle 2 and then hit a
  # single contended read on cycle 4 at the SAME head would inherit a count nobody can explain. The
  # streak means CONSECUTIVE failed reads, so every answer that is not one of the two failed-READ
  # tokens (`3:unreadable`, `8:surface-unknown` — the second added by #3440) clears it — INCLUDING
  # the retry inside that arm, which is the whole point of retrying.
  if [ "$CC_RC:$CC_TOKEN" != "3:unreadable" ] && [ "$CC_RC:$CC_TOKEN" != "8:surface-unknown" ]; then
    rm -f "$O/state/diffreadcount-$PR" 2>/dev/null || true
  fi
  # (#3440, review round 1) THE SAME STREAK RULE FOR THE RED-SURFACE BOUND. Without this the
  # counter accumulated over the head's whole lifetime, so "on N consecutive cycles" was a claim
  # the counter did not measure — a shard alternating red/green would burn strikes with no
  # consecutive run at all and park a head that was healthy half the time.
  if [ "$CC_RC:$CC_TOKEN" != "7:red-surface" ]; then
    rm -f "$O/state/redsurfacecount-$PR" 2>/dev/null || true
  fi
}

# ── #4919: LIVE PR ATTESTATION (body + admitted comments) ──────────────────────────────────────
# A verdict can travel on the PR (signed body marker and/or an admitted PR comment) while this
# box's per-box record store is absent or stale; verify that live artifact BEFORE buying another
# paid reviewer.
M1_CLEAN_MARKER_RE='^review recorded: reviews/([0-9]+)\.json verdict=clean @ ([0-9a-f]{40})( diff=([0-9a-f]{64}))? \(([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)\) sig=([0-9a-f]{64})$'
_m1_gate_key() {
  local k="${AI_REVIEW_GATE_KEY:-}" mk=""
  if [ -z "$k" ] && [ -f "$HOME/.pi/agent/.ai-review-gate-key" ]; then
    IFS= read -r mk < "$HOME/.pi/agent/.ai-review-gate-key" || true
    k="$mk"
  fi
  printf '%s' "$k" | tr -d '[:space:]'
}
_m1_marker_hmac_ok() { # <line> <key>
  local txt exp sig
  [[ "$1" =~ ^(.*)\ sig=([0-9a-f]{64})$ ]] || return 1
  txt="${BASH_REMATCH[1]}"; sig="${BASH_REMATCH[2]}"
  exp="$(printf '%s' "$txt" | command openssl dgst -sha256 -hmac "$2" 2>/dev/null | command awk '{print $NF}' || true)"
  [ -n "$exp" ] && [ "$exp" = "$sig" ]
}
_m1_live_marker_candidates() { # <head> -> "<body|comment><TAB><marker-line>"
  local target="${1:-}" want body comments rec assoc cbody line got sep_assoc=$'\037' sep_rec=$'\036'
  [ -n "${OR:-}" ] && [ -n "${PR:-}" ] && [ -n "$target" ] || return 0
  want="$(printf '%s' "$OR" | tr 'A-Z' 'a-z')"
  body="$(gh pr view "$PR" --repo "$OR" --json body --jq .body 2>/dev/null)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [[ "$line" =~ $M1_CLEAN_MARKER_RE ]] || continue
    [ "${BASH_REMATCH[1]}" = "$PR" ] || continue
    [ "${BASH_REMATCH[2]}" = "$target" ] || continue
    got="$(printf '%s' "${BASH_REMATCH[5]}" | tr 'A-Z' 'a-z')"
    [ "$got" = "$want" ] || continue
    printf 'body\t%s\n' "$line"
  done <<< "$body"
  comments="$(gh api "repos/$OR/issues/$PR/comments?per_page=100" --paginate --jq '.[] | "\(.author_association)\u001f\(.body | gsub("[\u001e\u001f]"; ""))" + "\u001e"' 2>/dev/null)"
  [ -n "$comments" ] || return 0
  while IFS= read -r -d "$sep_rec" rec; do
    # gh --jq emits a newline after each record's 0x1e terminator; it is transport framing, not
    # part of the next record's author_association.
    while [[ "$rec" == $'\n'* || "$rec" == $'\r'* ]]; do rec="${rec#?}"; done
    [ -n "$rec" ] || continue
    case "$rec" in *"$sep_assoc"*) ;; *) continue ;; esac
    assoc="${rec%%"$sep_assoc"*}"; cbody="${rec#*"$sep_assoc"}"
    case "$assoc" in OWNER|MEMBER|COLLABORATOR) ;; *) continue ;; esac
    while [[ "$cbody" == *[[:space:]] ]]; do cbody="${cbody%?}"; done
    [[ "$cbody" =~ $M1_CLEAN_MARKER_RE ]] || continue
    [ "${BASH_REMATCH[1]}" = "$PR" ] || continue
    [ "${BASH_REMATCH[2]}" = "$target" ] || continue
    got="$(printf '%s' "${BASH_REMATCH[5]}" | tr 'A-Z' 'a-z')"
    [ "$got" = "$want" ] || continue
    printf 'comment\t%s\n' "$cbody"
  done <<< "$comments"
}
_m1_live_marker_lines() { # <head> -> bare clean marker lines from body + admitted comments
  local rec tab=$'\t'
  _m1_live_marker_candidates "${1:-}" 2>/dev/null | while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    printf '%s\n' "${rec#*$tab}"
  done
}
_m1_live_marker_find() { # <head> -> sets M1_FOUND_MARKER{,_DIFF,_SOURCE}
  local target="${1:-}" key rec src line best="" best_diff="" best_src="" diff tab=$'\t'
  M1_FOUND_MARKER=""; M1_FOUND_MARKER_DIFF=""; M1_FOUND_MARKER_SOURCE=""
  [ -n "${OR:-}" ] && [ -n "${PR:-}" ] && [ -n "$target" ] || return 1
  key="$(_m1_gate_key)"
  [ -n "$key" ] && command -v openssl >/dev/null 2>&1 || return 1
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    src="${rec%%$tab*}"; line="${rec#*$tab}"
    _m1_marker_hmac_ok "$line" "$key" || continue
    diff=""
    if [[ "$line" =~ $M1_CLEAN_MARKER_RE ]]; then diff="${BASH_REMATCH[4]:-}"; fi
    if [ -z "$best" ] || { [ -z "$best_diff" ] && [ -n "$diff" ]; }; then
      best="$line"; best_diff="$diff"; best_src="$src"
    fi
  done <<EOF
$(_m1_live_marker_candidates "$target" 2>/dev/null)
EOF
  [ -n "$best" ] || return 1
  M1_FOUND_MARKER="$best"; M1_FOUND_MARKER_DIFF="$best_diff"; M1_FOUND_MARKER_SOURCE="$best_src"
  return 0
}
_m1_live_blocking_review_marker() { # <head> -> 0 = trusted blocking auto-rail marker at head (or unreadable)
  local target="${1:-}" comments rec rc=0 assoc cbody sep_assoc=$'\037' sep_rec=$'\036'
  [ -n "${OR:-}" ] && [ -n "${PR:-}" ] && [ -n "$target" ] || return 1
  comments="$(gh api "repos/$OR/issues/$PR/comments?per_page=100" --paginate --jq '.[] | "\(.author_association)\u001f\(.body | gsub("[\u001e\u001f]"; ""))" + "\u001e"' 2>/dev/null)" || rc=$?
  # An unreadable comment surface is not proof the blocking marker is absent; refuse the skip.
  [ "$rc" -eq 0 ] || return 0
  [ -n "$comments" ] || return 1
  while IFS= read -r -d "$sep_rec" rec; do
    while [[ "$rec" == $'\n'* || "$rec" == $'\r'* ]]; do rec="${rec#?}"; done
    [ -n "$rec" ] || continue
    case "$rec" in *"$sep_assoc"*) ;; *) continue ;; esac
    assoc="${rec%%"$sep_assoc"*}"; cbody="${rec#*"$sep_assoc"}"
    case "$assoc" in OWNER|MEMBER|COLLABORATOR) ;; *) continue ;; esac
    case "$cbody" in
      *"<!-- auto-rail-review:review-found-issues:${target}"*) return 0 ;;
    esac
  done <<< "$comments"
  return 1
}
_cc_live_marker_skip() { # 0 = live verified marker covers $HEAD and its surface is licensed
  local diff ph
  _m1_live_marker_find "$HEAD" || return 1
  if _m1_live_blocking_review_marker "$HEAD"; then
    echo "[merge $PR] live PR clean marker at head=$HEAD exists, but a trusted auto-rail review-found-issues marker for this head is present (or the comment surface was unreadable) — NOT skipping the review on the clean marker; the ordinary review/fix path decides (agent-infra#4919)" >> "$L.log"
    return 1
  fi
  diff="${M1_FOUND_MARKER_DIFF:-}"
  if ! [[ "$diff" =~ ^[0-9a-f]{64}$ ]]; then
    ph="$(RECORD_REVIEW_LOCAL_REPO="$REPO" "$RECORDER" --print-diff-hash "$PR" "$OR" 2>/dev/null)" || ph=""
    case "$ph" in ok$'\t'*) diff="${ph#*$'\t'}" ;; *) diff="" ;; esac
    [[ "$diff" =~ ^[0-9a-f]{64}$ ]] || {
      echo "[merge $PR] live PR marker at head=$HEAD is valid but carries no diff= digest and the live diff could not be read — cannot check its surface, so the ordinary review path decides" >> "$L.log"
      return 1
    }
  fi
  echo "[merge $PR] live PR attestation FOUND for head=$HEAD (${M1_FOUND_MARKER_SOURCE}) — checking its surface before deciding whether a review is owed (agent-infra#4919)" >> "$L.log"
  _cc_ask "$diff" "$HEAD"
  case "$CC_RC:$CC_TOKEN" in
    0:head)
      echo "[merge $PR] NO REVIEW ORDERED — a verified signed clean marker for head=$HEAD is already on the live PR (${M1_FOUND_MARKER_SOURCE}), and --check-carry licenses the head; skipping the duplicate fresh-context review (agent-infra#4919)" >> "$L.log"
      declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "live-pr-marker-already-attested"
      return 0 ;;
    0:red-base-owned)
      echo "[merge $PR] NO REVIEW ORDERED — a verified signed clean marker for head=$HEAD is already on the live PR (${M1_FOUND_MARKER_SOURCE}); its red surface is BASE-OWNED (named in the check-carry stderr above), so the review is skipped and the merge path decides (agent-infra#4919)" >> "$L.log"
      declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "live-pr-marker-already-attested-base-owned-red"
      return 0 ;;
    7:red-surface|8:surface-unknown)
      declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "live-marker-surface-refused:${CC_TOKEN:-unknown}"
      park "a verified signed clean marker for head=$HEAD is already on the live PR (${M1_FOUND_MARKER_SOURCE}), but --check-carry REFUSED its surface (token='${CC_TOKEN}', rc=$CC_RC). NOTHING WAS MERGED and NO review was ordered — a red build or a failed surface read is not a reason to buy a review. Fix or re-run the failing check(s) / the gh layer, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
      echo "[merge $PR] ABORT: live marker covers head=$HEAD but its surface answer was ${CC_TOKEN} — parked instead of buying a duplicate review" >> "$L.log"
      exit 3 ;;
    *)
      echo "[merge $PR] live PR marker at head=$HEAD was found (${M1_FOUND_MARKER_SOURCE}) but --check-carry answered rc=$CC_RC token=[${CC_TOKEN:-<none>}] (not a licence) — falling through to the ordinary review path" >> "$L.log"
      return 1 ;;
  esac
}

# _cc_rerecord — re-mint THIS record's OWN verdict at the CURRENT head, via the recorder's carry arm
# (its documented remedy for `carry`, `carry-patch` and `nodigest`: "do NOT run a review cycle").
# ⛔ IT REFUSES TO INVENT A VERDICT: the token comes from the record, and only a clean-family value
# is a value the recorder accepts (anything else would be re-signed as a claim no reviewer made).
_cc_rerecord() {
  local v f rec_head
  f="$(review_record_file_for_pr)" || return 1
  v="$(review_verdict_of "$f")"
  case "$v" in clean*) ;; *) return 1 ;; esac
  rec_head="$(review_head_of "$f")"
  [ -n "${rec_head:-}" ] || return 1
  CC_VERDICT="$v"
  # ⛔ THE POSITIONAL HEAD IS THE **REVIEWED** ONE, AND THERE IS NO `--expect-head` HERE. Both are
  # load-bearing, and the first draft of THIS fix got both wrong — it passed `$HEAD` (the live head
  # this worker just read) plus `--expect-head "$HEAD"`, which reads as the careful choice and is a
  # guaranteed no-op. Verified against the producer, not assumed:
  #   · `record-review.sh:2892` enters its CARRY arms only under `[ "$CURRENT_HEAD" != "$SHA" ]`.
  #     With `SHA == CURRENT_HEAD` no carry arm runs, `CARRY_ARM` stays empty, and `:3043`
  #     (`[ "$VERDICT" = clean ] && [ -z "$CARRY_ARM" ]`) then REFUSES for a missing `--evidence`
  #     (tortoise#7391) — exit 3, nothing written.
  #   · `--expect-head` cannot be carried onto this call AT ALL: `:2873` refuses whenever the PR head
  #     is not the pin, and a carry is precisely the case where it is not. That is the same reason
  #     `atomic-land.sh` documents this as the one call site that must not pin (recorded decision
  #     #1362 D1).
  # So the unpinned call was the ONLY thing that could ever work, and the pinned one bought the very
  # review this block exists to prevent — on `clean` records, which is the population #10255 and
  # #10188 are in. The log then said "did not produce a clean head-bound record" and named no cause.
  #
  # The race a pin would have covered is covered instead by the CALLER: the recorder re-reads
  # `CURRENT_HEAD` itself, re-binds only after proving the reviewed artifact unchanged, and applies
  # the target-head-red veto (#1575 clause E) before writing; `review_clean_at_head` then checks the
  # STORE against `$HEAD`. A push landing mid-call therefore leaves no clean record AT THIS HEAD and
  # the caller falls through to a review — fail-closed, without asking the recorder to do something
  # it refuses by design.
  # Same env as `_cc_ask`, and here it is load-bearing: this call is the one that actually re-binds a
  # `carry-code`/`carry-patch` record, and its carry arms run `code_identity_carry` themselves.
  RECORD_REVIEW_LOCAL_REPO="$REPO" "$RECORDER" "$PR" "$rec_head" "$v" "$OR" >> "$L.log" 2>&1
  CC_RE_RC=$?
  echo "[merge $PR] carry re-mint: record-review.sh $PR ${rec_head:0:12}… $v — rc=$CC_RE_RC (its own words are in the log above; an unchanged-head call is a FRESH mint and a 'clean' one is refused without --evidence, tortoise#7391)" >> "$L.log"
  [ "$CC_RE_RC" -eq 0 ]
}

# _cc_recover — rebuild a MISSING record from the PR body's SIGNED marker (#2872). The recorder
# verifies the HMAC itself and refuses an unverifiable or foreign marker, so a body edit cannot mint
# one; the store check afterwards is what turns "the recorder said ok" into "this head is covered".
#
# ⛔ A RESTORED RECORD NAMES THE HEAD THE MARKER NAMES, NOT THIS ONE (fresh review of #3037, P2).
# `--recover-body` takes its `head_sha` from the marker (record-review.sh writes `$RB_HEAD`), so on a
# PR whose head moved after the review — `gh pr update-branch`, or any base refresh on a `strict=true`
# repo, which is this fleet's NORMAL flow — recovery SUCCEEDS into a record for the OLD head and
# `review_clean_at_head` correctly refuses it. The pre-fix block stopped there and bought a full
# review, which is precisely the purchase #2872 is about: the record did not exist on this box BEFORE
# the recovery, so the first `--check-carry` could only answer `norecord` (it has no digest to
# compare). NOW it can — so the question is asked a second time, with the recovered record in the
# store, and the carry re-mint finishes what the recorder's own contract prescribes. If the diff
# really changed, `--check-carry` says `fresh` and a review is bought exactly as before — this arm
# can only ever convert a PAID review into a PROVEN carry, never the reverse (fail-closed).
_cc_recover() {
  local rec_head
  "$RECORDER" --recover-body "$PR" "$OR" >> "$L.log" 2>&1 || return 1
  if review_clean_at_head; then
    # ⛔ A RECORD-FILE VERDICT IS NOT A SURFACE READING (#3440, review round 3, BLOCKING).
    # `review_clean_at_head` is a STORE check: it answers "is there a clean record at this head",
    # and it never looks at CI. This arm used to set CC_OWED=1 and return on that alone, so on the
    # #2872 population — the record absent on THIS box and a signed marker in the body at the
    # CURRENT head, i.e. the whole reason the verb exists — a PR-caused red (or an unreadable
    # surface) was read as mergeable with no check-runs read anywhere in the run. That is the
    # false PASS #3440 exists to close, and in GATE mode step 4 is not rail-gated, so nothing else
    # would have caught it. So the surface is ASKED about before the merge, and only the two
    # licence tokens cover the head.
    _cc_ask
    case "$CC_RC:$CC_TOKEN" in
      0:head)
        echo "[merge $PR] RECOVERED — the PR body's SIGNED marker verified, the record was rebuilt at head=$HEAD, and the head's CHECK SURFACE carries no red group that is not base-owned; no review ordered (the MERGE still runs below)" >> "$L.log"
        CC_OWED=1
        return 0 ;;
      0:red-base-owned)
        echo "[merge $PR] RECOVERED — the marker verified and the record covers head=$HEAD, but ⛔ THE HEAD'S CHECK SURFACE IS RED and every red group also reproduces on the base (the groups are named in the check-carry stderr above). ⛔ Base ownership here is the RECORDER's same-name comparison — in gate mode nothing else re-measures it, so this is a named residual, not a guarantee. No review ordered (a red build is not a review finding); the merge below is what this run decided to risk" >> "$L.log"
        CC_OWED=1
        return 0 ;;
      7:red-surface|8:surface-unknown)
        # ⛔ A BROKEN TREE OR A FAILED READ IS NOT A REASON TO BUY A REVIEW, and this arm has no
        # bounded retry of its own — so it PARKs rather than looping `exit 0` for ever (the
        # inert-enforcer shape this file refuses). Stated asymmetry: the main path retries a red
        # surface SURFACE_TRIES times before parking; on this cross-box recovery population the
        # first refusal parks, because a durable red/gh fault on a head that was already recovered
        # once needs a human look, and a flaky shard re-arms on the next push (the park is
        # head-keyed).
        park "the record for head=$HEAD was RECOVERED from the PR body's signed marker and its verdict is clean, but --check-carry REFUSED it: token='${CC_TOKEN}' (rc=$CC_RC). $([ "$CC_TOKEN" = "red-surface" ] && printf 'The head'"'"'s CHECK SURFACE IS RED and the red is the PR'"'"'s own — the groups are named in the check-carry stderr in this log.' || printf 'The head'"'"'s CHECK SURFACE COULD NOT BE READ — a failed read is not a green one.') NOTHING WAS MERGED and NO review was ordered (a red build is not a review finding). Fix or re-run the failing check(s) / the gh layer, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
        echo "[merge $PR] ABORT: check-carry refused the RECOVERED record at head=$HEAD (token=${CC_TOKEN}) — parked with the surface named, because nothing may merge over it and a review would not fix it" >> "$L.log"
        exit 3 ;;
    esac
    echo "[merge $PR] RECOVERED — the marker verified and the record was rebuilt at head=$HEAD, but --check-carry answered rc=$CC_RC token=[${CC_TOKEN:-<none>}] (not one this caller may act on), so the ordinary recovery path below decides" >> "$L.log"
  fi
  rec_head="$(review_head_of "$(review_record_file_for_pr)")"
  # ⛔ THE RECOVERED HEAD IS NOT ALWAYS A DIFFERENT ONE (fresh review of #3037, P2-1). This line used
  # to say "which is NOT this head ($HEAD)" unconditionally — but `review_clean_at_head` also refuses
  # a record that IS at this head with a shallow tier (`clean-micro`/`clean-low`), which is the named
  # residual at :598-:604. Printing "head X … which is NOT this head (X)" on that path is a log line
  # that contradicts itself and sends the reader at the wrong cause.
  if [ -n "${rec_head:-}" ] && [ "$rec_head" = "$HEAD" ]; then
    echo "[merge $PR] RECOVERED at head=${rec_head:0:12}…, which IS this head — but its verdict is [$(review_verdict_of "$(review_record_file_for_pr)")], not full 'clean' (a shallow tier falls to a review, and would park at the signed-marker guard anyway); asking --check-carry again so the recorder's own answer, not this predicate, decides" >> "$L.log"
  else
    echo "[merge $PR] RECOVERED at head=${rec_head:0:12}…, which is NOT this head ($HEAD) — asking --check-carry again now that a record exists on this box (before the recovery it could only answer 'norecord')" >> "$L.log"
  fi
  _cc_ask
  case "$CC_RC:$CC_TOKEN" in
    0:head)
      if review_clean_at_head; then CC_OWED=1; return 0; fi ;;
    0:red-base-owned)
      # (#3440) The record covers the head; the reds are the base's. Same action as `0:head`, and
      # the red is NAMED — never a bare green. ⛔ THE LOG NAMES THE BRANCH IT TOOK (review round 3,
      # P1): this arm is reached on a TOCTOU between the two asks, where the record may sit at THIS
      # head, so it must not claim "an older head" unconditionally.
      if review_clean_at_head; then
        CC_OWED=1
        echo "[merge $PR] RECOVERED AND CARRIED — the restored record is clean at head=$HEAD and the head's CHECK SURFACE is RED but BASE-OWNED (groups named in the check-carry stderr above); no review ordered (a red build is not a review finding), the merge below is the rail's/this run's decision" >> "$L.log"
        return 0
      elif _cc_rerecord && review_clean_at_head; then
        CC_OWED=1
        echo "[merge $PR] RECOVERED AND CARRIED — the record restored from the body covers an older head and the reviewed artifact is UNCHANGED (re-recorded $CC_VERDICT at head=$HEAD) — but ⛔ the head's CHECK SURFACE IS RED and BASE-OWNED (groups named in the check-carry stderr above); no review ordered, the merge below is the rail's/this run's decision" >> "$L.log"
        return 0
      fi ;;
    7:red-surface|8:surface-unknown)
      # (#3440) Reached when the recovered record is NOT clean at this head: a red build or a failed
      # read must not become a 20-40 minute review. PARK — the caller's `4:*`/`0:*` arms would
      # otherwise report "a review is owed" for a token that says no such thing.
      park "check-carry answered '${CC_TOKEN}' for head=$HEAD while recovering this PR's record from the body (rc=$CC_RC). The recovered verdict does not cover this head either, and a red surface / a failed READ is not a reason to buy a review. Nothing was merged and no review was ordered. Fix or re-run the failing check(s), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
      echo "[merge $PR] ABORT: check-carry answered ${CC_TOKEN} during recovery at head=$HEAD — parked rather than buying a review for a broken tree or a failed read" >> "$L.log"
      exit 3 ;;
    0:carry|5:*|6:*)
      if _cc_rerecord && review_clean_at_head; then
        echo "[merge $PR] RECOVERED AND CARRIED — the record restored from the body covers an older head and the reviewed artifact is UNCHANGED across the head move: re-recorded $CC_VERDICT at head=$HEAD, no review ordered (the MERGE still runs below)" >> "$L.log"
        CC_OWED=1
        return 0
      fi ;;
  esac
  echo "[merge $PR] RECOVERED at head=${rec_head:0:12}… but it does not cover head=$HEAD and it did not carry (check-carry rc=$CC_RC token=[${CC_TOKEN:-<none>}], re-mint rc=${CC_RE_RC:-not attempted}) — a review is owed" >> "$L.log"
  return 1
}

_cc_ask
# (#3440) `8:surface-unknown` joins this arm: it is the SAME shape of fact — a read that
# failed, on the same gh layer, with the same remedy (retry) and the same reason not to buy
# a review (a failed read is not a changed artifact). It shares the bound below because the
# counter is a count of CONSECUTIVE FAILED READS for this head, and both verbs are reads of
# it; giving the surface its own counter would let a box alternate the two faults for ever.
if [ "$CC_RC:$CC_TOKEN" = "3:unreadable" ] || [ "$CC_RC:$CC_TOKEN" = "8:surface-unknown" ]; then
  # ⛔ THE RETRY AND THE ARM BELOW ARE KEYED ON THE **TOKEN**, NOT ON rc (fresh review of #3037,
  # P1-5). `3` is the recorder's GENERAL refusal code: a pin refusal (`--expect-head: the PR head is
  # … NOT the … you named`), an uncheckable pin, usage, and any recorder that does not implement the
  # verb all exit 3 too. Keying on rc alone made every one of them read as a TRANSPORT failure and
  # ended the worker with `exit 0` — no park, no marker, no review, state unchanged — which is the
  # silent no-op this PR exists to remove, re-introduced at the one arm that answers "nothing is
  # owed". Only the verb's OWN `unreadable` answer is a failed READ; anything else falls to the `*`
  # arm below (a review is owed), which is today's behaviour. The retry is narrowed with it: a
  # refusal cannot become an answer by waiting, and CC_RETRY_SECS is real wall-clock.
  # ⛔ AN UNREADABLE DIFF IS NOT A CHANGED ONE, and the verb's own text asks for a RETRY. One inline
  # retry, because the alternative — reading a contended gh queue as "a review is owed" — is the
  # 20-40 minute purchase this whole block exists to prevent.
  echo "[merge $PR] check-carry=${CC_TOKEN} — RETRYING once in ${CC_RETRY_SECS}s (a failed read is not a changed artifact)" >> "$L.log"
  sleep "$CC_RETRY_SECS"
  _cc_ask
fi

case "$CC_RC:$CC_TOKEN" in
  0:head)
    # The record is bound to THIS head. It still has to SAY clean (P1-2) — `--check-carry` answers
    # head-binding, never verdict quality.
    if review_clean_at_head; then
      CC_OWED=1
      echo "[merge $PR] CARRY — a CLEAN record is bound to head=$HEAD (check-carry rc=0 token=head); no review cycle ordered, and the merge proceeds below" >> "$L.log"
    else
      echo "[merge $PR] a record is bound to head=$HEAD but its verdict is [$(review_verdict_of "$(review_record_file_at_head)")], not full 'clean' — a HEAD-BOUND answer is not a CLEAN one, so a review is owed and the fixer/no-verdict handling below is unchanged" >> "$L.log"
    fi ;;
  0:carry)
    # The head MOVED and the reviewed diff did not. The recorder's own guidance is "do NOT re-review
    # … land it", and landing needs the record re-bound to the CURRENT head (rail check (c) reads a
    # marker at the current head, and `record_at_head` is what makes step 3a reachable).
    if _cc_rerecord && review_clean_at_head; then
      CC_OWED=1
      echo "[merge $PR] CARRY — the reviewed diff is unchanged across the head move; re-recorded $CC_VERDICT at head=$HEAD, no review ordered, and the merge proceeds below" >> "$L.log"
    else
      echo "[merge $PR] check-carry=carry (rc=$CC_RC), but the carry re-mint did not produce a clean head-bound record (re-mint rc=${CC_RE_RC:-not attempted}) — a review is owed" >> "$L.log"
    fi ;;
  5:*|6:*)
    # nodigest (5) / carry-patch and carry-code (6): all say RE-RECORD AT THE CURRENT HEAD, do NOT run
    # a review cycle — #1377 for a rebase whose every reviewed line is byte-identical, and #4384 for a
    # head move whose only delta is the comment surface (`code_identity_carry` proved the code equal).
    # ⛔ ONE ARM, not one per token: the action is identical and the token is named in the log below,
    # so a `carry-code` answer cannot silently fall into the catch-all and buy a review.
    if _cc_rerecord && review_clean_at_head; then
      CC_OWED=1
      echo "[merge $PR] check-carry rc=$CC_RC (${CC_TOKEN}) — its own remedy is a re-record, not a review: re-recorded $CC_VERDICT at head=$HEAD, no review ordered, merge proceeds below" >> "$L.log"
    else
      echo "[merge $PR] check-carry rc=$CC_RC (${CC_TOKEN}) says re-record rather than re-review, but the re-record did not produce a clean head-bound record (re-mint rc=${CC_RE_RC:-not attempted}) — falling through to a review, which is then the only remaining way to cover this head (fail-closed, and still cheaper than the unconditional review this block replaces)" >> "$L.log"
    fi ;;
  3:unreadable|8:surface-unknown)
    # Still unreadable after the retry — the PR's DIFF, or (from #3440) the head's CHECK
    # SURFACE. ⛔ DO NOT PAY AND DO NOT MERGE ON A GUESS, and note this arm is the one that
    # makes `8:surface-unknown` behave: without it the token fell to `*` and bought a
    # 20-40 minute review over a gh read that simply FAILED.
    # ⛔ AND DO NOT TRY RECOVERY HERE — IT CANNOT SUCCEED BY CONSTRUCTION (fresh review of #3037,
    # P3-2). `unreadable` is reachable ONLY after the recorder found a record for this PR and repo
    # whose digest proved a valid identity: `record-review.sh:1926` answers `norecord`/4 when there is
    # no record, `:1966` answers `nodigest`/5 when it has no usable digest, and only then `:1984`
    # answers `unreadable`/3. `--recover-body` REFUSES exactly in that state (`:2132-2135` — "recovery
    # fills an ABSENCE and will not replace it", exit 5). So the `if _cc_recover` that used to sit
    # here was a DEAD CALL, and its comment ("recovery … reads the PR BODY, not the diff, so it can
    # resolve this state") asserted the opposite of the producer's contract — on the one population
    # where the box is already contending for `gh`, i.e. where an extra recorder call is least free.
    # Nothing is lost by dropping it: a record DELETED mid-cycle makes the next cycle answer
    # `norecord`/4, and the `4:*` arm below runs recovery with its precondition actually true.
    # The BOUND below is the whole remedy for this state.
    # ⛔ BOUNDED, AND IT PARKS AT THE CAP (fresh review of #3037, P3-1). The retry above is
    # per-CYCLE, so on a DURABLE unreadable state — the measured 2026-10-22 shape this file records
    # at :70-76, where the gh wrapper chain resolved to itself, every `gh` call returned EMPTY and
    # the worker refused EVERY merge for the life of the condition — `exit 0` loops each sweep
    # forever: three recorder calls, one log line, nothing that ever fires and nothing in-band that
    # names the gh layer. Every other repeated state in this file is bounded (`RAIL_TRIES` +
    # `parked-<PR>`, `MAX_REVIEW_TRIES` + `reviewdisp-*`, the gate poll window), so this one is too.
    # ⛔ HEAD-KEYED, with `RAIL_TRIES`'s own shape (a new head resets the count — the budget belongs
    # to the HEAD) and its `is_limit` guard (`[ -ge ]`/`$(( +1 ))` on a huge digit string errors FALSE
    # on bash 3.2 and the cap is silently missed). ⛔ BELOW the cap it still exits 0 and parks
    # NOTHING: one contended read is a transport blip and parking on it would blame the PR for it.
    DR_TRIES="${DIFFREAD_TRIES:-3}"
    if ! is_limit "$DR_TRIES"; then
      echo "[merge $PR] DIFFREAD_TRIES='$DR_TRIES' is not an integer in range — using 3" >> "$L.log"
      DR_TRIES=3
    fi
    DR_F="$O/state/diffreadcount-$PR"; DR_H=""; DR_N=0
    if [ -f "$DR_F" ]; then read -r DR_H DR_N < "$DR_F" 2>/dev/null || true; fi
    is_limit "${DR_N:-}" || DR_N=0
    [ "${DR_H:-}" = "${HEAD:-}" ] || DR_N=0
    DR_N=$((DR_N + 1))
    # ⛔ THE WRITE MUST BE ABLE TO FAIL LOUDLY (fresh review of #3037, P2). A `|| true` here makes
    # the bound BEST-EFFORT: on a read-only $O/state, a full disk, or — the shape this file already
    # records for `reviewdisp-$PR` at :1405 — a DIRECTORY named `diffreadcount-$PR`, the count is
    # never persisted, the next cycle reads nothing, DR_N is 1 again, and the cap can NEVER fire.
    # The worker would loop `exit 0` for ever while the log printed `(1/3)` every cycle and claimed
    # the state was bounded — an INERT ENFORCER. This is exactly why `rev_budget_spend` (:1298)
    # returns `unwritable` and its caller parks instead of assuming a budget it does not have.
    if ! printf '%s %s\n' "${HEAD:-}" "$DR_N" > "$DR_F" 2>/dev/null; then
      park "the diff-read counter for head=$HEAD CANNOT BE WRITTEN ($DR_F), so DIFFREAD_TRIES cannot bound this head and the worker would retry an unreadable diff for ever. Make $O/state writable (rm -rf a stray DIRECTORY named diffreadcount-$PR), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '${DR_F}'"
      echo "[merge $PR] ABORT: state/diffreadcount-$PR is unwritable — the diff-read bound cannot be kept, so this head is parked instead of re-looped" >> "$L.log"
      exit 3
    fi
    # (#3440) NAME WHICH READ FAILED. The two tokens reaching this arm are different
    # questions on the same transport (the PR's diff, and the head's check surface), and a
    # park message that named only the diff would send the operator to the wrong place.
    if [ "$CC_TOKEN" = "surface-unknown" ]; then READ_WHAT="the head's CHECK SURFACE"; else READ_WHAT="the PR's DIFF"; fi
    if [ "$DR_N" -ge "$DR_TRIES" ]; then
      park "${READ_WHAT} could not be READ at head=$HEAD for $DR_N consecutive cycle(s) — check-carry answered '${CC_TOKEN}' and no verified body marker covers this head. A failed READ is not a changed artifact, so nothing was paid for and nothing was merged; a durable failed READ is a gh-layer fault on THIS box (a wrapper chain resolving to itself, an expired/unreadable token, a hard 5xx), not a fault of the PR. Fix the gh layer (bin/harness status reports gh=CANNOT-REACH-REAL-GH for exactly this), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '$DR_F'"
      echo "[merge $PR] ABORT: ${READ_WHAT} was UNREADABLE $DR_N time(s) at head=$HEAD (cap $DR_TRIES) — parked with the gh layer named, because an unbounded exit-0 loop never surfaces itself" >> "$L.log"
      exit 3
    fi
    echo "[merge $PR] check-carry=${CC_TOKEN} after a retry and no verified body marker covers head=$HEAD — ${READ_WHAT} UNREAD, NOTHING PAID, NOTHING MERGED. A failed read is not a changed artifact; RETRY next cycle ($DR_N/$DR_TRIES — a re-review is 20-40 min and would not be evidence of anything)" >> "$L.log"
    declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "unreadable-diff-or-surface:${CC_TOKEN:-unknown}"
    exit 0 ;;
  0:red-base-owned)
    # (#3440) THE RECORD COVERS THE HEAD; THE SURFACE IS RED BUT BASE-OWNED. This is the
    # shape #3355 measured: a clean diff, a fully red surface, and every red reproducing
    # on main. Two wrong answers are available here and both are worse than this one:
    #   · `*` → "a fresh review is owed" — 20-40 minutes to be told the build is red for a
    #     reason the PR did not cause;
    #   · treating it as `0:head` SILENTLY — which is exactly the bare green #3440 exists
    #     to end.
    # So: the same ACTION as `0:head` (the record is bound; carry on) and the red NAMED in the
    # log — never the bare green #3440 exists to end.
    # ⛔ WHAT ACTUALLY VERIFIES IT DEPENDS ON THE POPULATION, AND THE FIRST VERSION OF THIS
    # COMMENT CLAIMED THE WRONG ONE (review of #3440, round 1). On a RAIL repo this arm is
    # unreachable by construction (a record at this head short-circuits into `rail_attempt`
    # before `--check-carry` is asked), so the population that DOES reach it is gate mode —
    # where step 4 is a raw client merge gated only on `$REVIEW_GATE`, and the rail never
    # measures anything. There, the ONLY evidence that the red is base-owned is the recorder's
    # own `(app, name)` comparison in `cc_surface_gate`, which cannot tell "fails on main for
    # reason A" from "fails here for reason B". That is a NAMED RESIDUAL, not a guarantee: the
    # groups are logged so a reader can see what was accepted, and a wrong classification lands
    # a red tree. It is NOT a regression — pre-#3440 this head carried (and merged) with no
    # surface read at all — but no future reader should inherit the stronger claim.
    if review_clean_at_head; then
      CC_OWED=1
      echo "[merge $PR] CARRY — a CLEAN record is bound to head=$HEAD (check-carry rc=0 token=red-base-owned). ⛔ THE HEAD'S CHECK SURFACE IS RED, and every red group also reproduces on the base — this is NOT a green head and NOT a green attestation: the groups are named in the check-carry stderr above. No review is ordered (a red build is not a review finding), and the merge below is the RAIL's decision, which exempts base-owned reds only against its own reproduction" >> "$L.log"
    elif _cc_rerecord && review_clean_at_head; then
      # ⛔ THE CARRY POPULATION LANDS HERE, AND IT USED TO FALL INTO A PAID REVIEW (#3440 review
      # round 3, P1). `red-base-owned` is emitted by the producer's CARRY arm as well as its
      # head-bound arm, so the ordinary shape — a record at an OLDER head whose reviewed diff is
      # unchanged, with reds that reproduce on the base — arrives with `review_clean_at_head` FALSE.
      # Pre-fix that state ran the `else` below: a 20-40 minute review the recorder had just proved
      # unnecessary (its own answer says the diff is unchanged), and a log line asserting a
      # HEAD-BOUND record that did not exist. This branch is the `0:carry` remedy, with the red
      # still NAMED — which is the whole difference #3440 asks for.
      CC_OWED=1
      echo "[merge $PR] CARRY — the reviewed diff is unchanged across the head move and every red group reproduces on the base; re-recorded $CC_VERDICT at head=$HEAD, no review ordered. ⛔ THE HEAD'S CHECK SURFACE IS RED and BASE-OWNED (groups named in the check-carry stderr above) — never a green attestation, and base ownership here is the recorder's same-name comparison, a NAMED RESIDUAL in gate mode" >> "$L.log"
    else
      echo "[merge $PR] check-carry=red-base-owned (rc=$CC_RC): the head's CHECK SURFACE IS RED but base-owned, yet the carry re-mint did not produce a clean head-bound record (re-mint rc=${CC_RE_RC:-not attempted}) — a review is owed. Base ownership does NOT make this head green" >> "$L.log"
    fi ;;
  7:red-surface)
    # (#3440) THE HEAD IS RED AND THE PR CAUSED IT — NOT mergeable, and NOT a review's job.
    # Two wrong answers are available and both are worse than this one:
    #   · the `*` arm → a 20-40 minute review to be told a build is broken. A red check is not
    #     a review finding, and paying does not turn it green;
    #   · continuing to the merge (what `0:head` does) → in GATE mode step 4 is a raw client
    #     merge gated only on `REQ`, so the PR's OTHER red checks are not in its path at all.
    #     Proceeding there would land a tree the producer just called NOT mergeable.
    # So: pay nothing, merge nothing, and RETRY — a flaky shard re-runs green and the next
    # cycle answers `head`. BOUNDED like every other repeated state in this file (a durable
    # PR-caused red needs a fix; an unbounded `exit 0` loop would never surface itself).
    SURF_TRIES="${SURFACE_TRIES:-3}"
    if ! is_limit "$SURF_TRIES"; then
      echo "[merge $PR] SURFACE_TRIES='$SURF_TRIES' is not an integer in range — using 3" >> "$L.log"
      SURF_TRIES=3
    fi
    SF_F="$O/state/redsurfacecount-$PR"; SF_H=""; SF_N=0
    if [ -f "$SF_F" ]; then read -r SF_H SF_N < "$SF_F" 2>/dev/null || true; fi
    is_limit "${SF_N:-}" || SF_N=0
    [ "${SF_H:-}" = "${HEAD:-}" ] || SF_N=0
    SF_N=$((SF_N + 1))
    if ! printf '%s %s\n' "${HEAD:-}" "$SF_N" > "$SF_F" 2>/dev/null; then
      park "the red-surface counter for head=$HEAD CANNOT BE WRITTEN ($SF_F), so SURFACE_TRIES cannot bound this head and the worker would retry a red surface for ever while claiming to be bounded. Make $O/state writable (rm -rf a stray DIRECTORY named redsurfacecount-$PR), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '$SF_F'"
      echo "[merge $PR] ABORT: state/redsurfacecount-$PR is unwritable — the red-surface bound cannot be kept, so this head is parked instead of re-looped" >> "$L.log"
      exit 3
    fi
    if [ "$SF_N" -ge "$SURF_TRIES" ]; then
      park "check-carry answered 'red-surface' for head=$HEAD on $SF_N consecutive cycle(s) (cap $SURF_TRIES): the head's CHECK SURFACE IS RED and every red group is this PR's own (the producer named them in the check-carry stderr in this log; a base-owned red answers 'red-base-owned' instead). Nothing was paid for and nothing was merged — a red build is not a review finding. Fix or re-run the failing check(s), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '$SF_F'"
      echo "[merge $PR] ABORT: the check surface is RED at head=$HEAD ($SF_N/$SURF_TRIES) — parked so the failure surfaces instead of re-looping" >> "$L.log"
      exit 3
    fi
    echo "[merge $PR] ⛔ check-carry=red-surface: head=$HEAD carries a RED check surface that is NOT shown base-owned (the groups are named in the check-carry stderr above). NOT MERGEABLE and NOT a review's job — NO review ordered, NOTHING merged. RETRY next cycle ($SF_N/$SURF_TRIES — a re-run that goes green answers 'head' next time)" >> "$L.log"
    declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "red-surface-retry"
    exit 0 ;;
  4:*)
    # No record anywhere on this box: the #2872 case. The verdict may still travel in the body.
    # ⛔ `_cc_recover` CAN EXIT 3 (it parks a RECOVERED record whose surface is red or unreadable) —
    # it never falls through on a refusal: the non-zero return IS the branch test, so a refusal is a
    # DECISION here rather than a silent fall-through. (This script runs `set -u` and NO `set -e`;
    # an earlier version of this comment credited errexit, which is not active in this file.)
    if ! _cc_recover; then
      echo "[merge $PR] no record and no verified body marker for head=$HEAD on this box — a fresh review is owed" >> "$L.log"
    fi ;;
  0:*)
    # rc 0 with an answer this caller may not act on. ⛔ THIS IS THE FAIL-OPEN THE TOKEN CLOSES: a
    # recorder that does not implement the verb (a stub, a replica, a box not yet re-provisioned, a
    # wrapper that ignores unknown flags) exits 0 with its own output, and keying on rc alone read
    # that as "the record already covers this head". It is NO ANSWER, not an authorisation.
    echo "[merge $PR] --check-carry answered rc=0 with [${CC_TOKEN:-<empty>}], which is not 'head'|'carry' — a recorder that does not implement the verb answers 0 too, so rc alone is NOT an authorization; treating it as NO answer" >> "$L.log"
    # ⛔ `_cc_recover` CAN EXIT 3 (it parks) — it never falls through on a refusal: the `if !` form
    # makes the non-zero return the branch test (this script runs `set -u`, NOT `set -e`, so nothing
    # here depends on errexit).
    if ! _cc_recover; then
      echo "[merge $PR] …and no verified body marker covers head=$HEAD — a fresh review is owed" >> "$L.log"
    fi ;;
  *)
    # 1 fresh (the diff genuinely changed), 2 usage, or anything unrecognised: the pre-#2872
    # behaviour, unchanged. An unknown rc is treated as "no answer" — an allow-list, never a deny
    # list, so a value nobody anticipated cannot become an authorization. ⛔ THIS INCLUDES rc=3 WITH
    # AN ANSWER THAT IS NOT `unreadable` (a pin refusal, an unimplemented verb): it is a REFUSAL, not
    # a transport failure, so it must reach the review/record path (which is where the pin arms
    # classify it and park) — never the silent `exit 0` the `3:*` arm used to end on.
    echo "[merge $PR] check-carry rc=$CC_RC (${CC_TOKEN:-<none>}) — a fresh review is owed (nothing here may skip one)" >> "$L.log" ;;
esac

# A same-head issue edit can leave the code record current and the closure
# review stale. When the PR body proof is ready, review the new scope.
if [ "${CLOSURE_REVIEW_REQUIRED:-0}" -eq 1 ]; then
  CC_OWED=0
elif [ "$CC_OWED" -eq 1 ]; then
  CLOSURE_RECHECK_RC=0
  closure_proof_for_merge || CLOSURE_RECHECK_RC=$?
  if [ "$CLOSURE_RECHECK_RC" -eq 5 ]; then
    CLOSURE_REVIEW_REQUIRED=1
    CC_OWED=0
  elif [ "$CLOSURE_RECHECK_RC" -ne 0 ]; then
    echo "[merge $PR] REFUSED: closure proof did not validate. See $L.log." >&2
    exit 4
  fi
fi

# ── 1) fresh-context review, POSTED as a PR comment (the audit artifact) ──────
# ⛔ agent-infra-SPECIFIC, and NOT in the tortoise original: the NO-SEARCH bound inside this prompt.
# The reviewer's cwd is the MAIN checkout, which has no `.venv`, so a prompt that only says "run
# .venv/bin/python" sends the agent hunting for an interpreter — and a `find` over $HOME blocks for
# minutes (measured >120s cold, ~25 min under load), burning the whole 30-minute budget with NO
# verdict (measured incidence: 43 of 124 reviewer runs ended at the cap, and 7 of 7 cap-hits in one
# window produced nothing). Tortoise #8484/#8589 gives the reviewer its own DETACHED checkout and
# removes the cause; that commit is NOT ported here yet. Until it is, this bound is what protects the
# box, and it stays as defence in depth afterwards — do NOT drop it in a re-port from tortoise.
cat > "$L-reviewer.txt" <<EOF
$REVIEW_RESEARCH_BRIEF

You are a FRESH-CONTEXT code reviewer for $OR. Review PR #$PR (branch $BR). Report only — do not fix code.
    cd $REPO && git fetch origin main --quiet
    gh pr view $PR --repo $OR --json title,body,files
    gh pr diff $PR --repo $OR
Read the changed files IN FULL at the PR head (\`git show origin/$BR:<path>\`), not just the diff hunks. Read skills/code-review/SKILL.md for the discipline.
Report ONLY HIGH-confidence real issues: correctness bugs; security (injection/auth bypass/secrets); VACUOUS tests (would pass on the pre-fix code — prove it); an UNDELIVERED functional deliverable (behaviour the PR claims and the diff does not implement — NEVER PR-body phrasing, count wording, or a commit-message nit); regressions; fail-open paths; repo-rule violations — especially a NEW test file missing from config/ci-surfaces.yml (the manifest-integrity leg fails and the file is never selected). An internal code or test COMMENT, a non-contract docstring, inline review-cycle provenance, a restated count or commit-message wording is NON-BLOCKING (P3) — report it, do not rank it above P3.
⛔ NON-VACUITY IS PART OF YOUR VERDICT (agent-infra#3442), not an optional courtesy. Your comment MUST carry a \`## MUTATION ATTRIBUTION\` block: for every assertion the diff ADDS or CHANGES, name the edit that reverts the behaviour and the row that goes RED — the block above (brief-gate.sh --section reviewer) states the shape and the three rules. If the diff adds no assertion, write \`NO NEW ASSERTIONS: <why>\`. A CLEAN verdict without that block is INCOMPLETE, and \`record-review.sh\` will refuse to mint the record (exit 3) — so the merge cannot happen. An assertion whose value cannot vary under ANY mutation of the diff is a FINDING: make it reachable or delete it.
TEST EXECUTION IS NOT AVAILABLE TO YOU. Your cwd is the main checkout and it has NO \`.venv\`. Do NOT go looking for an interpreter:
  ⛔ NEVER run \`find\`, \`rg\`, \`du\`, \`mdfind\` or a recursive \`ls\` outside the repository root — above all never under \`$HOME\`, \`/Users\`, \`/private/tmp\`. A \`find\` over the home directory BLOCKS for many minutes (measured: >120s cold, ~25 min under load) and has burned entire 30-minute review budgets, returning NO verdict at all.
  ⛔ Do not run \`uv sync\`, and do not create a virtualenv.
If a point can only be settled by EXECUTING code, report it as \`UNVERIFIED\` and name the exact command that would settle it — the fixer runs tests, not you. Reasoning from the source is expected and is sufficient for everything else.
Bound every command: explicit paths, \`-maxdepth\`, and never run the whole suite.

## REQUIRED for PRs using a closing keyword
Read the Closure Proof Table contract in the installed code-review skill.
Run the shared closure-proof.py inventory for this PR at head $HEAD, review all
issue comments and perform the read-only Tortoise WorkItem and Goal walk. Use
existing test run and operational evidence. Include your own Closure Proof
Table in your review comment. Missing proof or an open gap blocks CLEAN.

## REQUIRED: post your review as a PR comment (this is the merge-gate audit artifact)
Write your review to a file, then:
    gh pr comment $PR --repo $OR --body-file <your-review-file>
Your comment MUST state the outcome plainly and MUST NOT contain an unresolved assertion. Forbidden phrases in a CLEAN comment: "issues remain", "N issues remain", "unresolved issues", "NOT CLEAN", "requires human attention", "auto-fix stalled/failed/reached cap".

## SHAPE OF A CLEAN COMMENT — zero BLOCKING (P0-P2) findings (agent-infra#4384)
A P3-only round is a CLEAN verdict, NOT an ISSUES verdict. Report the P3s, and do not let them read as
an open finding: an \`ISSUES <n> P3\` verdict records an advisory and mints no clean record, so the PR is
parked instead of merged. So when EVERY finding you have is P3 (or you have none), the comment you post
must:
  a) open with exactly:  Outcome: CLEAN (0 blocking findings)
  b) list the P3 items under this heading:  ### Non-blocking notes (P3)
     and never write "N issues remain", "unresolved issues" or "issues remain" anywhere in it
  c) carry your \`## MUTATION ATTRIBUTION\` block (required for a clean record — the block above)
  d) close with the CLEAN line below.

## FINAL MESSAGE — exactly one line:
    CLEAN <the comment URL that gh pr comment printed>
  for a CLEAN verdict — including a P3-only one (see the shape above), or, if you found BLOCKING
  (P0-P2) issues:
    ISSUES <n> <P0|P1|P2>
⛔ EXACTLY THOSE TWO FIELDS AND NOTHING AFTER THE RANK (agent-infra#4241). No prose, no parenthetical,
no list of the ranks: the rank is judged from this line alone, by a machine, and any rank-shaped token
on it OTHER THAN \`P3\` reads as BLOCKING (the safe direction — a false blocking costs a fixer round, a
false \`P3\` would ship an unfixed defect). That is why \`ISSUES 2 P3 (no P1/P2 findings)\` is read as
blocking: the parser cannot tell a negated mention from a rank, so do not write one. The only token
that can ever read as cosmetic is \`P3\` itself — \`P0\`, \`P1\`, \`P2\`, and any other \`P<digit>\` you might
invent all block, so there is no spelling of "cosmetic" worth guessing at.
⛔ THE RANK ON THAT LINE IS WHAT DECIDES WHETHER YOUR FINDINGS AUTHORISE A PUSH (agent-infra#4241).
It is the HIGHEST severity among the findings you are reporting, using the same P0/P1/P2 ranks your
comment already assigns: \`P0\`-\`P2\` mean blocking (a fixer is dispatched and will push, which is
correct). The retired shape — \`ISSUES 2 P3\` for two prose nits — is kept ONLY as the fail-closed
fallback: it records an advisory, mints no clean record and parks the PR, so do not use it. A P3-only
round is a CLEAN verdict with the notes under \`### Non-blocking notes (P3)\` (see the shape above).
⛔ AN OMITTED RANK READS AS P1: if you are unsure whether something blocks, emit \`ISSUES\` for it and
the finding stays blocking — never write \`P3\` to avoid a fix.
Do NOT modify code, commit, or merge.
EOF
# ── the VERDICT → STATE mapping (agent-infra#2132) ────────────────────────────────────────────
# ONE place decides which state a reviewer's final line leaves a head in, because the CONTROLLER
# acts on the state and on nothing else:
#   ISSUES     -> needsfix-<PR>-<head>      findings exist, so a FIXER is the remedy
#   NO-VERDICT -> needsreview-<PR>-<head>   nothing was reviewed, so the remedy is another REVIEW
# ⛔ THESE ARE NOT THE SAME REMEDY, AND CONFLATING THEM IS THE LOOP #2132 NAMES. The reviewer cap is
# measured, not hypothetical — the no-search bound above records 43 of 124 reviewer runs ending at
# the cap with no verdict. The single `*)` arm this replaces wrote the FIXER marker for every one of
# those, so the controller spent a MAX_FIX_TRIES attempt on a head nobody had reviewed: the fixer
# pushed, the push invalidated the signed review by design, the gate stayed red, the next cycle did
# it again — and the PR was finally parked "needs a human" having never converged, with the gate's
# `FAILED:ai-review-gate` indistinguishable from a genuine rejection. A fixer cannot act on findings
# that do not exist; only another review can.
verdict_class() {
  local n
  case "${1:-}" in
    CLEAN*)  printf 'CLEAN' ;;
    # ⛔ THE COUNT IS PART OF THE VERDICT (review round 3, P3). "ISSUES" alone does not mean findings
    # exist — `ISSUES 0` says the reviewer found NONE, and a bare prefix match turned that into a fixer
    # authorisation, spending a MAX_FIX_TRIES attempt on a head with nothing to fix.
    # ⛔ AND IT IS PARSED WITHOUT WORD SPLITTING (review round 4, P3). `set -- $n` is unquoted, so the
    # count was GLOB-EXPANDED against merge-one's cwd (the repo): a final line of `ISSUES *` became the
    # repo's first top-level entry, and a repo carrying a top-level all-digit name then yielded class
    # ISSUES with no count — the very authorisation this function exists to refuse. Strip the leading
    # blanks with parameter expansion and keep the leading digit run; no splitting, no globbing, and a
    # 10-digit bound keeps the value away from `-ge` (which errs FALSE on bash 3.2).
    ISSUES*)
      n="${1#ISSUES}"
      while :; do case "$n" in ' '*|'	'*) n="${n#?}" ;; *) break ;; esac; done
      # ⛔ A SEPARATOR BEFORE THE COUNT IS TOLERATED (review round 7, P3). `ISSUES: 3` / `ISSUES - 3`
      # are formatting variants of a verdict that DID report findings; treating them as "no verdict"
      # withheld the fixer and parked the head with a reason telling a human to fix the reviewer's
      # budget. The class decision is "does a count >= 1 exist", not "does the line match the
      # prompt's template" — so strip a leading non-digit run. No splitting and no globbing: a bare
      # `ISSUES *` still has no digit and reads NO-VERDICT.
      n="${n#"${n%%[0-9]*}"}"
      n="${n%%[!0-9]*}"
      case "$n" in ''|*[!0-9]*) printf 'NO-VERDICT' ;; *)
        if [ "${#n}" -le 9 ] && [ "$n" -ge 1 ]; then printf 'ISSUES'; else printf 'NO-VERDICT'; fi ;;
      esac ;;
    *)       printf 'NO-VERDICT' ;;
  esac
}

# ⛔ `verdict_class()` IS DEFINED ABOVE THE SPAWN, NOT WHERE IT IS FIRST USED (agent-infra#4416).
# The transport-death refund below sits INSIDE the review branch, immediately after the verdict is
# extracted and BEFORE `review_round_spend` — because a refunded zero-verdict transport death must
# not bank a round — so the classifier has to exist above that point. Keeping it here also means the
# definition cannot drift below a caller again without this note moving with it.

# ⛔ THE ATTEMPT IS MARKED IN FLIGHT BEFORE THE REVIEWER STARTS (agent-infra#2971). Everything
# below this line can end the process without a verdict — the cap kill, a TERM from the reaper, an
# `exit` on a path this file has not foreseen — and `review_abandoned_record` (EXIT trap) is what
# turns each of those into a COUNTED failed attempt with its reason instead of a log that just stops.
if [ "${CC_OWED:-0}" != "1" ] && [ "${CLOSURE_REVIEW_REQUIRED:-0}" -ne 1 ] && _cc_live_marker_skip; then
  CC_OWED=1
fi
if [ "${CC_OWED:-0}" = "1" ]; then
  # ── 1b) NO REVIEW IS OWED — AND THE MERGE STILL IS (review of #3037, P0-1) ─────────────────
  # ⛔ THIS IS THE WHOLE POINT OF THE BLOCK ABOVE: skip the 20-40 minute PAID step, not the run.
  # LAST=CLEAN is not a synthesised verdict — it is the verdict the record itself carries, and the
  # signed marker behind it is VERIFIED below (~:1280) before anything merges. REV_RECORDED=1 keeps
  # the EXIT recorder inert: this run did not abandon a review, it did not order one.
  LAST="CLEAN"
  REV_RECORDED=1
  echo "[merge $PR] NO REVIEW ORDERED — a clean record already covers head=$HEAD; continuing to the merge path with the recorded verdict (the signed marker is verified below)" >> "$L.log"
else
# ⛔ THE ROUND CEILING IS CONSULTED HERE TOO, NOT ONLY IN THE CONTROLLER (fresh review of #3441, P1).
# `orch-loop.sh` refuses and parks at `MAX_REVIEW` on its DISPATCH arm, but THIS file is reachable
# directly — `chain-<N>`, `fix-one.sh`, `lane-merge.sh` and a hand-run operator all invoke it — and it
# never read the ceiling at all, so a direct review bought round `n+1` past a budget that was already
# spent. The documented bound was therefore "exact for controller-dispatched reviews, delayed by at
# most one direct review" (README §4 said so in as many words); nothing enforced the delay, and on the
# direct paths the ceiling was unbounded. Reading it HERE — above the reviewer start, so no reviewer
# is paid for and NO ROUND IS SPENT — makes the bound true on every ingress instead of one.
# ⛔ IT IS DELIBERATELY NOT GATED ON `REV_PAID`: the controller's own decision is not a licence to
# bypass this one (a stale or hand-set `REV_PAID=1` is exactly the caller the `max()` floor defends
# against above), and a refusal here costs nothing because the round has not been spent yet.
# ⛔ READ FRESH, NOT `_rr_prev`: that value was captured at the top of the file, before the claim
# block and everything after it, and a concurrent reviewer on this box may have written the book since.
# 0 = REPORT-ONLY (`MAX_REVIEW=0`, the same idiom `orch-loop.sh::review_ceiling_report_only` uses):
# the ceiling is disabled here, so NOTHING is refused and NOTHING is parked — and, by the guard in
# `review_round_spend` above, no round is BANKED either. This ingress still buys the review, because a
# direct caller asked for it; the controller's dispatch arm is the one that dispatches nothing.
# ⛔ THE MESSAGE READS THE COERCED MAX, NOT THE RAW KNOB (fresh review of #3441, P2). The DECISION
# below runs `_rr_ceiling_hit`, which coerces a garbage or oversized `MAX_REVIEW` to the documented
# default; printing the RAW value on the next lines made the one machine-read line carry a non-numeric
# field (`REVIEW-CEILING 4242 rounds=10/garbage`) while the decision it reports used 10 — a line that
# disagrees with the refusal it describes. `orch-loop.sh` cannot hit this (it normalises MAX_REVIEW at
# startup); this file has no such early normalisation, so it coerces at the one place it reads.
_rr_max="$(_rr_coerce_max "${MAX_REVIEW:-}")"
_rr_now="$(_rr_read_book)"
if _rr_ceiling_hit "$_rr_now" "$_rr_max"; then
  # ⛔ THE PARK IS KEYED TO THE HEAD, LIKE EVERY OTHER PARK IN THIS FILE: a push re-arms the whole
  # `parked-<PR>` guard, but it does NOT re-arm the round book (cumulative ACROSS heads by design), so
  # the check above refuses again at the new head and re-parks it. That is the intended shape — the loop
  # this bounds spans heads, so a push can never buy its way out of it.
  # Exit 3 = refused BEFORE the paid step with the cause left in `parkreason-<PR>`, which is the code
  # `chain-<N>` propagates and `lane-merge.sh` already reads as BLOCKED (not 75, whose readers report a
  # capacity refusal and would tell an operator to wait for a quieter box).
  park "REVIEW-CEILING $PR rounds=${_rr_now}/${_rr_max} head=${HEAD:-?} — the per-PR review-round budget is SPENT, so NO further review is bought at this head. This is an ESCALATION EVENT, never a pass, and it is NOT a capacity refusal: nothing was spent here and waiting will not clear it. A push does NOT re-arm this book (it is cumulative across heads); only a CLEAN verdict or the PR leaving the queue clears it. ⛔ \`rounds=999999999\` is not a spent budget — it is an UNREADABLE book (a directory at the path, or corrupt content), which BOTH readers coerce to the 9-digit ceiling on purpose. To re-arm deliberately: rm -rf '$O/state/reviewround-$PR' '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' (rm -rf, not rm -f: a DIRECTORY at the counter survives rm -f, which is how this state used to have no exit)"
  echo "[merge $PR] REVIEW-CEILING $PR rounds=${_rr_now}/${_rr_max} head=${HEAD:-?} — refusing to buy review round $(( _rr_now + 1 )); no reviewer started and NO round was spent (direct ingress, not the controller's dispatch arm)" >> "$L.log"
  exit 3
fi
REV_STARTED=1
# ⛔ THIS BOUND IS STILL BELOW THE PROGRESS ALLOWANCE, AND THAT IS A KNOWN, NAMED RESIDUAL RATHER
# THAN AN OVERSIGHT (agent-infra#2888). The wall stopped being a lane's primary bound: it must sit ABOVE
# the 2700 s progress allowance or it pre-empts the rule that decides wedged-vs-slow, and `run_agent`
# now warns at arm time when it does not. This reviewer run is the one shipped call site where the wall
# is still SHORTER than the allowance (1800 < 2700), so a reviewer killed here is censored the same way
# a lane was.
# ⛔ THIS CORRECTION IS NOW ITSELF SUPERSEDED (agent-infra#4416), AND THE DIRECTION MATTERS. It used to
# say "`lane-bound.sh` says so on every review" was FALSE, because this file's own `run_agent` was a
# plain `sleep` watchdog that never invoked `lane-bound.sh`. That is no longer true: the reviewer now
# goes through `spawn-gate.sh::run_agent`, which DOES arm the bound through `lane-bound.sh watch` and
# DOES warn at arm time when the wall pre-empts the progress allowance — so the warning the old
# corrective paragraph said nobody emits is emitted, on this path, today. ⛔ AND `LANE_BOUND_WALL_S`
# NOW REACHES THIS REVIEWER, because it is read by the one `run_agent` this file calls — which is why
# the clamp note below still matters: the knob can move the wall, and `CLAIM_LEASE` is derived from
# `REVIEW_TIMEOUT`, not from the resolved wall. That is a NAMED RESIDUAL, not a claim the knob is
# unreachable: a `LANE_BOUND_WALL_S` above `REVIEW_TIMEOUT` can now end a reviewer LATER than the lease
# it holds, so raise the two together (agent-infra#2888).
#
# It is not fixed here because the bound is not free to raise ALONE. `CLAIM_LEASE` is
# `${REVIEW_TIMEOUT:-1800} + _gw + 300` — assigned ABOVE this block, from the EFFECTIVE wait — and
# `_gw` is `GATE_POLL_TRIES x GATE_POLL_SECS` clamped to [900, 86400]: 900 s at the defaults, but
# 1800 s on a box running `GATE_POLL_SECS=60`, and up to 86400 s. `claims.sh` CLAMPS any lease ABOVE
# that keying's ceiling `CLAIM_TTL_MAX` (43200 since agent-infra#4034; 9600 before it), and its test is
# a STRICT `-gt`, so a lease of exactly
# the ceiling is never clamped. The reviewer bound therefore stays un-clamped only while
# `REVIEW_TIMEOUT + _gw + 300 <= 43200` — 42000 s at the default 900 s gate wait, and 41100 s on a
# box running `GATE_POLL_SECS=60` (`43200 − 1800 − 300`; ⛔ 3900 is that box's whole merge TERM, not
# its `_gw`). Past that threshold the lease is pinned at 43200 and the clamp
# erodes the post-review headroom, reaching ZERO at `REVIEW_TIMEOUT` = 43200; only ABOVE 43200 does
# the
# claim actually expire under a reviewer that is still running — a second lane free to take the claim
# mid-review, which is the exact silent-park `claims.sh` guards against.
# ⛔ NO LINE NUMBERS IN THIS PARAGRAPH, ON PURPOSE. Round 8 cited `:364` and `claims.sh:1151`; they
# were exact when written, and the round-8 review then found that round 7 had shipped four stale line
# references by inserting two lines above them. A reference that has to be re-counted is a reference
# that will rot, so the anchors here are the code text and the paragraph above.
# ⛔ CORRECTION (review round 7, P2 — re-verified against the clamp test and the `CLAIM_LEASE`
# assignment, both anchored by code text above): this
# block used to read `CLAIM_TTL_MAX - 1200` = **6000** s, and to conclude that the 7200 s backstop
# "would produce a 7200 s reviewer holding a claim that expires at 6000". That arithmetic is from when
# `CLAIM_TTL_MAX` was 7200; #2999 raised it to 9600 (and agent-infra#4034 to 43200), so the threshold is
# 42000 at the default gate wait
# and the conclusion was false on both of its numbers — a 7200 s bound yields an 8400 s lease, which
# is NOT clamped at all. It is the same stale-9600 arithmetic this PR corrects in `claims.sh` and in
# BOTH of the README's statements of the derivation (the ceiling paragraph and, since review round 12,
# the `REVIEW_TIMEOUT + 1200` form in the registry section — a count is not given here, because the
# round that wrote "the third place" left a fourth live in `claim-orphan.test.sh`). What is true now: the
# shipped pair is a 36000 s backstop (agent-infra#4034) -> a 37200 s lease (`FIX_BOUND + 1200`), and
# 37200 <= 43200 leaves 6000 s of headroom, so the clamp is not the reason this bound
# stays at 1800 — raising it is simply a change nobody has made. The two numbers are still one
# decision (raise `CLAIM_TTL_MAX` with the reviewer bound, in one change, with `claim-orphan.test.sh`
# re-derived), because a bound past the threshold pins the lease at 43200 and spends the merge
# headroom. Tracked on agent-infra#2888 (comment), not as a peer issue: same root cause, different
# call site.
# ⛔ THE REVIEW ROUND IS AN INPUT TO THE SPAWN, VIA THE BRIEF (`BRIEF_ROUND`, agent-infra#4416).
# `spawn-gate.sh::run_agent` forwards it to `brief_gate_run`, which forwards it to
# `brief-gate.sh --check <brief> reviewer <round>` — the round-4+ `COMPARABLES:` mandate (#3441) is
# enforced on THAT argument, so a caller that does not set it briefs a round-7 review as round 1 and
# the mandate cannot be expressed. `REVIEW_ROUND` is the value this file already computed from the
# book at the top, and it is what the brief's own `--section reviewer "$REVIEW_ROUND"` call used, so
# the two cannot disagree about which round this is.
# ⛔ THE BRIEF-GATE TELEMETRY IS TAGGED AT THE CALL SITE (agent-infra#4350). `spawn-gate.sh::
# brief_gate_run` defaults `BRIEF_GATE_CALLER` to `spawn-gate`, and since agent-infra#4416 this file no
# longer has a `run_agent` of its own to tag from — so without this prefix the reviewer path, which is
# the ONLY gate on the FIRST-REVIEW path for every own-lane PR, would be attributed to `spawn-gate`
# with every lane and fixer dispatch and the per-caller measurement would not exist. The same prefix is
# carried by `lane.sh` (`BRIEF_GATE_CALLER=lane`), `fix-one.sh` (`fix-one`), and the direct
# `brief-gate.sh` callers (`orch-send`, `safe-send`, `nonblocking-dispatch`).
BRIEF_ROUND="$REVIEW_ROUND"
BRIEF_GATE_CALLER=merge-one run_agent "${REVIEW_TIMEOUT:-1800}" "$L.log" "$L-reviewer.txt" "reviewer PR #$PR"
AGENT_RC=$?
# ── ONE REFUSAL BLOCK, GATED ON THE ONE FACT THAT MEANS "NO AGENT RAN" ────────────────────────────
# `AGENT_STARTED` is written by `spawn-gate.sh::run_agent` IMMEDIATELY BEFORE the `pi` spawn, so
# `AGENT_STARTED=0` after the call means exactly one thing: no reviewer process was started. Every
# arm below is therefore a REFUSAL, and the three invariants are stated once instead of per-arm:
#   1. NO marker is written. A `needsfix` would authorise a fixer against findings nobody produced and
#      a `needsreview` would spend one of `MAX_REVIEW_TRIES` for a review that never started; ten of
#      those burn `MAX_REVIEW` with ZERO reviews and park the PR `REVIEW-CEILING rounds=10/10` with a
#      diagnosis nobody made (the #1716/#1720 class this file exists to stop).
#   2. NO round is banked: `REV_STARTED` and `AGENT_STARTED` both go to 0, so `review_round_spend_at_exit`
#      — which requires BOTH — stays inert through the EXIT trap as well as through the arm.
#   3. The controller's PRE-BOOKED dispatch attempt is refunded (`revbail`, only when `REV_PAID=1`):
#      the controller increments `state/reviewdisp-<PR>` BEFORE it spawns and cannot see this outcome.
# ⛔ WHY THE CODES ARE THE HARNESS'S AND NOT THE SHIM'S (agent-infra#4416). This file used to call `pi`
# directly and so had to decode the installed shim's own 76/78/84 — the load, fork and memory codes —
# because no `run_agent` sat between them. It now goes through `spawn-gate.sh::run_agent`, which
# TRANSLATES those into `AGENT_LOAD_REFUSED`/`AGENT_FORK_REFUSED`/`AGENT_MEM_REFUSED` and adds the
# refusals this file never had a code for at all: disk (77), capability (71), stale checkout (85),
# network (87), harness skew (83), brief (80) and "no pi on PATH" (127).
# ⛔ THE CODES KEEP THEIR READERS. `75` is what `lane-merge.sh:1538-1539` greps the merge log for
# (`reviewer NOT started|load gate`) and what `chain-merge.sh` narrates as re-dispatchable on load
# — so the load arm exits 75, while fork exits `${AGENT_FORK_REFUSED:-73}` (waiting for load cannot
# clear a box out of processes). 73/77/81/71/85/87/83 are named per-code because their remedies are
# DIFFERENT and unreconcilable (drain/restart / reclaim disk / let lanes finish / repair the box /
# advance the checkout / fix DNS / redeploy), and telling an operator to "wait for load" for any of
# them is the instrument-false-positive class this harness keeps removing.
# ⛔ 78 IS NOT PRODUCER-EXCLUSIVE, AND THE ARM SAYS SO. `AGENT_BRIEF_REFUSED` is 80, but
# `brief-gate.sh`'s own `BRIEF_GATE_UNAVAILABLE` is 78 and `run_agent` returns a validator failure
# VERBATIM — so a 78 here means "the brief gate could not verify", never "this box is out of
# processes" (a fork refusal is translated to 73 before it can reach this file).
if [ "${AGENT_STARTED:-0}" = "0" ]; then
  REV_STARTED=0
  AGENT_STARTED=0
  declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "refused:${AGENT_RC:-?}"
  if [ "$AGENT_RC" = "75" ]; then
    echo "[merge $PR] reviewer NOT started (pi spawn-point load gate) — no verdict, NO marker written (a needsfix marker would authorise a fixer and a needsreview marker would spend one of MAX_REVIEW_TRIES for a review that never started); re-dispatched when 1-min load falls below MAX_LOAD" >> "$L.log"
    exit 75
  elif [ "$AGENT_RC" = "73" ]; then
    echo "[merge $PR] reviewer NOT started (spawn point FORK floor) — this box is out of PROCESSES, so waiting for load will not help; no verdict, NO marker, no round spent; re-dispatched when the box drains (agent-infra#2293)" >> "$L.log"
    exit "${AGENT_FORK_REFUSED:-73}"
  elif [ "$AGENT_RC" = "77" ]; then
    echo "[merge $PR] reviewer NOT started (DISK gate) — the '[disk-gate] REFUSED' line above names the volume and both terms (below the floor, or no headroom for one lane's tree). No verdict, NO marker, no round spent; reclaim space (cloud-cell-supervisor.sh prune --caches) — this will NOT clear by waiting" >> "$L.log"
    exit 77
  elif [ "$AGENT_RC" = "81" ]; then
    echo "[merge $PR] reviewer NOT started (pi spawn-point MEMORY gate) — no verdict, NO marker written (a needsreview marker would spend one of MAX_REVIEW_TRIES for a review that never started, and three of those park the PR); re-dispatched when resident lanes finish and release their working set — this does NOT clear by waiting for load, the [mem-gate] line carries the reading and the floor; no review round spent" >> "$L.log"
    exit 81
  elif [ "$AGENT_RC" = "71" ]; then
    echo "[merge $PR] reviewer NOT started (CAPABILITY gate) — this box could not complete one model call and RETURN (#2935); the '[capability-gate] REFUSED' line above names WHICH reading refused. No verdict, NO marker, no round spent; waiting cannot clear it: repair the box (installed pi/extension set, provider credential) or dispatch the PR elsewhere" >> "$L.log"
    exit 71
  elif [ "$AGENT_RC" = "85" ]; then
    echo "[merge $PR] reviewer NOT started (STALE-CODE gate) — the checkout the probe measured is more than CELL_PREFLIGHT_MAX_BEHIND commits behind origin/main (#3932). No verdict, NO marker, no round spent. Advance the checkout the probe named (bash scripts/checkout-hygiene/cell-checkout-converge.sh --repo <repo>) — do NOT dispatch the PR elsewhere, the measured fleet state was every cell behind" >> "$L.log"
    exit 85
  elif [ "$AGENT_RC" = "87" ]; then
    echo "[merge $PR] reviewer NOT started (NETWORK gate) — preflight proved unanimous deterministic DNS/TLS failure on this box (#2833); the '[network-gate] REFUSED' line above carries class= and code=. No verdict, NO marker, no round spent; run 'bash scripts/lib/cell-dns-diag.sh' or dispatch the PR to a healthy peer" >> "$L.log"
    exit 87
  elif [ "$AGENT_RC" = "${AGENT_BRIEF_REFUSED:-80}" ]; then
    echo "[merge $PR] reviewer NOT started (BRIEF gate) — no verdict, NO needsfix marker; the reviewer brief failed brief-gate.sh, which is a harness defect: fix the brief's build, not the PR" >> "$L.log"
    echo "[merge $PR] brief refused (harness defect) — no reviewer started; see $L.log" >&2
    exit "${AGENT_BRIEF_REFUSED:-80}"
  elif [ "$AGENT_RC" = "78" ]; then
    echo "[merge $PR] reviewer NOT started (BRIEF gate could not VERIFY, rc 78) — brief-gate.sh itself is missing or unusable, so nothing validated the brief and no reviewer was started. No verdict, NO marker, no round spent; this is a harness/provisioning fault on THIS box, not a property of the PR (78 is NOT the fork floor — a fork refusal is translated to 73 before it can reach this file). Redeploy: bash scripts/orchestrator-harness/deploy-harness.sh --repo . --o \$O" >> "$L.log"
    exit 78
  elif [ "$AGENT_RC" = "${AGENT_HARNESS_SKEW_REFUSED:-83}" ]; then
    echo "[merge $PR] reviewer NOT started (HELPER/SYNC gate: capacity.sh not resolvable from the spawn gate) — no verdict, NO marker written; this is not a property of this PR or this box: sync the helper pair with a VERIFIED redeploy (bash scripts/orchestrator-harness/deploy-harness.sh --repo . --o \$O) wherever reviewers run, then re-dispatch. Do NOT dispatch the PR elsewhere: every box with these files refuses identically" >> "$L.log"
    echo "[merge $PR] reviewer NOT started (helper/sync refusal) — no verdict, no marker; see $L.log" >&2
    exit "${AGENT_HARNESS_SKEW_REFUSED:-83}"
  elif [ "$AGENT_RC" = "127" ]; then
    echo "[merge $PR] reviewer NOT started — no identifiable real pi on PATH (rc 127). No verdict, NO marker, and NO review round spent; this is a CONFIG break, not capacity: fix PATH (or run the real binary by absolute path) rather than waiting" >> "$L.log"
    echo "[merge $PR] REVIEWER NOT STARTED: no identifiable pi on PATH (rc 127) — config, not capacity; see $L.log" >&2
    exit 127
  else
    # ⛔ AN UNRECOGNISED CODE IS STILL A REFUSAL, NEVER A VERDICT. The pre-#4416 arms covered six codes
    # and every other one fell THROUGH to the verdict extractor, where an empty log became
    # NO-VERDICT — a spent round, a `needsreview` marker and eventually a park, for a reviewer nobody
    # started. The `*` arm refuses on the code it was given (never a fabricated one), which keeps the
    # caller's remedy decision honest and can never mint a marker.
    echo "[merge $PR] reviewer NOT started (unrecognised refusal rc=${AGENT_RC:-?}) — the spawn returned a code this file does not classify, so this is treated as NO AGENT RAN: no verdict, NO marker, no round spent, and the paid dispatch attempt is refunded. Read the [$AGENT_RC] / [pi-gate] / gate line in the log for the reading" >> "$L.log"
    _ref_rc="${AGENT_RC:-1}"
    case "$_ref_rc" in ''|0|*[!0-9]*) _ref_rc=1 ;; esac
    exit "$_ref_rc"
  fi
fi
# ⛔ THE VERDICT IS EXTRACTED HERE — ABOVE THE SPEND AND ABOVE THE TRANSPORT REFUND (agent-infra#4416).
# The order is load-bearing in one direction only, and it is the direction that costs a PR: a reviewer
# that produced a usable verdict must be PAID FOR and acted on, whatever the transport did while it
# worked. So the extraction comes first, then the refund may only fire for NO-VERDICT, and only then
# is the round banked. ⛔ THE EXTRACTOR MUST ADMIT THE SAME SEPARATORS THE CLASSIFIER DOES (review
# round 8, P2). The pattern required a SPACE after the token, so a reviewer whose final line was
# `ISSUES: 3` produced an EMPTY `LAST` — the round-7 tolerance in `verdict_class` was unreachable, the
# fixer was withheld, up to MAX_REVIEW_TRIES paid re-reviews were spent, and the head was parked. A
# classifier tolerance that the producer can never deliver is an inert guard; the suite pinned only
# the helper, so it stayed green. (Both halves are pinned now: this expression is driven by the suite
# against every accepted form.)
# ⛔ THE VERDICT LINE IS EXTRACTED WITH BUILTINS, NOT `grep | tail | tr` (round-26 review, P1). This fed
# `case "$LAST" in CLEAN*)` → `record-review.sh` → the signed marker, so a shimmed `grep`/`tail` that
# keeps only CLEAN lines FABRICATES the verdict and the run mints an attestation for a head no reviewer
# read — the thing AGENTS.md forbids. Measured: a reviewer log ending `ISSUES 3` yielded `LAST=[CLEAN]`
# with the shim and `[ISSUES 3]` without it. Read line by line with a builtin loop; the LAST match wins,
# exactly as `tail -1` did, and `\r` is stripped from the field remainder without `tr`.
LAST=""
if [ -f "$L.log" ]; then
  while IFS= read -r _vln || [ -n "$_vln" ]; do
    case "$_vln" in
      # The ORIGINAL regex was `^(CLEAN|ISSUES)([[:space:]]|:|-)` — note it required a following
      # character, so a BARE `CLEAN` line was never a verdict. That set is preserved exactly here; adding
      # the bare form would widen what mints an attestation, which is the opposite of this file's rule.
      CLEAN[[:space:]]*|CLEAN:*|CLEAN-*|ISSUES[[:space:]]*|ISSUES:*|ISSUES-*)
        _vln="${_vln//$'\r'/}"; LAST="$_vln" ;;
    esac
  done < "$L.log"
fi
# ── A BOUNDED, REFUNDABLE TRANSPORT DEATH AT ZERO VERDICT (#2833 Track 2, agent-infra#4416) ───────
# `run_agent` attributes a run-scoped TRANSPORT death (`LANE_TRANSPORT_DEATH=1`: DNS/TLS failures that
# every rotation hit, or pool churn on a run that did not exit 0). When that produced NO VERDICT, the
# 20-40 minute reviewer run told us nothing about the PR — re-running it is the only remedy, and the
# attempt it consumed must therefore be REFUNDED rather than charged, or three transport blips park a
# healthy PR as `REVIEW-CEILING`/`NEEDS-REVIEW` for a network that was already broken.
# ⛔ THE BOUND IS THE POINT, AND IT IS FAIL-CLOSED. `transport_refund_try` admits at most
# `MAX_TRANSPORT_REFUNDS` (default 2) per (PR, head), increments atomically, and answers
# `cap|corrupt|unwritable` on anything it cannot prove — a FIFO, a dangling symlink, a directory, a
# non-numeric counter. A refund path that cannot tell `cap` from `ok` is an UNBOUNDED retry storm: the
# exact OOM/SIGKILL class the recorded #2653/#2971 decision (and `cell-remote-dispatch.sh` Rule A)
# exists to prevent, so the counter lives in `state/` and is one of the two files synced BOTH ways
# across a Mac/cell pair.
# ⛔ IT APPLIES ON BOTH `REV_PAID=0` AND `REV_PAID=1`, DELIBERATELY. On the direct ingresses
# (`chain-<N>`, `fix-one.sh`, an operator) THIS file is the one that books the attempt, so withholding
# `review_round_spend` is the refund. On `REV_PAID=1` the controller booked it, and the `revbail` marker
# is what moves the refund across the process boundary. Enforcing the cap on only one half would leave
# the other unbounded.
# ⛔ AND A VALID VERDICT NEVER REACHES HERE. `CLEAN`/`ISSUES` bypass the refund entirely: the reviewer
# delivered the artifact the run was bought for, so the transport was noisy, not fatal — discarding it
# would throw away the outcome AND buy the review again (the "completion-marker trap" the Phase-1.5
# research names).
if [ "${AGENT_STARTED:-0}" = "1" ] && [ "${LANE_TRANSPORT_DEATH:-0}" = "1" ] \
   && [ "$(verdict_class "${LAST:-}")" = "NO-VERDICT" ]; then
  _rtr_cap="${MAX_TRANSPORT_REFUNDS:-2}"
  is_limit "$_rtr_cap" || _rtr_cap=2
  if _is_sha40 "${HEAD:-}" && transport_refund_try "$O/state/revtransportrefund-$PR-$HEAD" "$_rtr_cap"; then
    REV_STARTED=0
    AGENT_STARTED=0
    REV_RECORDED=1
    declare -F _m1_write_revbail >/dev/null 2>&1 && _m1_write_revbail "transport-death:${LANE_TRANSPORT_REASON:-unknown}"
    echo "[merge $PR] TRANSPORT DEATH at head=$HEAD with NO VERDICT (reason=${LANE_TRANSPORT_REASON:-unknown} rotations=${LANE_TRANSPORT_ROTATIONS:-0} rc=$AGENT_RC) — refunded, transport refund $TRANSPORT_REFUND_COUNT/$_rtr_cap: NO review round is banked, NO marker is written, and the remedy is another REVIEW. The reviewer delivered nothing about this PR because the network did not carry it" >> "$L.log"
    # Guaranteed non-zero: a refunded run must never be readable as a successful one, and `pi` shares
    # the 0-255 namespace with the gate codes (a `pi` that exited 0 produced no verdict either).
    [ "${AGENT_RC:-0}" = "0" ] && AGENT_RC=1
    exit "$AGENT_RC"
  else
    _is_sha40 "${HEAD:-}" || { TRANSPORT_REFUND_WHY="bad-head"; TRANSPORT_REFUND_COUNT="?"; }
    # FAIL CLOSED: no refund, so the run is charged exactly like any other verdict-less run, and the
    # reason it was not refunded is NAMED — an unrefunded transport death that logs nothing is how a
    # broken counter silently becomes an outage.
    echo "[merge $PR] TRANSPORT DEATH at head=${HEAD:-<empty>} with NO VERDICT (reason=${LANE_TRANSPORT_REASON:-unknown} rc=$AGENT_RC) but the transport refund was REFUSED ($TRANSPORT_REFUND_WHY, count=${TRANSPORT_REFUND_COUNT:-?}/$_rtr_cap) — failing CLOSED: the round IS banked below and the NO-VERDICT state is recorded, exactly as for a run that never refunds. 'cap' is the intended bound; 'corrupt'/'unwritable'/'bad-head' means $O/state/revtransportrefund-$PR-${HEAD:-<empty>} is not a plain readable counter for a 40-hex head and needs repair" >> "$L.log"
  fi
fi
# ⛔ THE ROUND IS SPENT **HERE**, AND THIS FILE IS ITS ONLY WRITER (#3441). It sits BELOW every
# refusal arm above, because those are the arms whose own words are "no reviewer ran", and below the
# transport refund, because a refunded run was never charged. `AGENT_STARTED=1` is the whole test:
# it is written immediately before the `pi` spawn by `run_agent`, so it means a reviewer process
# actually existed. The CONTROLLER does not write this book at all. ONE WRITER, ONE RULE: a round is
# spent when a reviewer RUNS. (A refunded transport death clears `AGENT_STARTED`, which is how this
# guard and the refund cannot disagree.)
# A FAILED WRITE IS NAMED, never swallowed: an unwritable counter makes THIS bound inert while the
# per-head budget still binds, so it is a log line and not a park.
# ⛔ THE WRITE ITSELF LIVES IN `review_round_spend()` (defined near the round block at the top of the
# file, because the EXIT trap must be able to reach it).
if [ "${AGENT_STARTED:-0}" = "1" ]; then review_round_spend; fi
fi
echo "[merge $PR] verdict: ${LAST:-<none>}" >> "$L.log"


# finding_severity <verdict-line> — the RANK the reviewer attached to its findings, as the state
# machine must act on it (agent-infra#4241). Prints one of:
#   BLOCKING   P1 or P2 present, or NO RANK AT ALL. Fail CLOSED: a legacy verdict line (`ISSUES 3`,
#              written by the pre-#4241 prompt) and a findings count with no per-finding rank must
#              keep the fixer authorisation they always had. An absent rank is never read as
#              "cosmetic" — that would turn a format drift into a silent downgrade of the gate.
#   ADVISORY   ranks are present and the highest is P3 (cosmetic only).
# ⛔ ONLY THE VERDICT LINE IS READ, NEVER A SCAN OF THE REVIEWER'S PROSE. The reviewer's comment and
# this log share a file, so "somewhere in the text there is a P3" would let a quoted code fragment,
# a file name or a reply (`P3` in a sentence about a different PR) suppress a real P1's fixer. The
# rank is therefore a property of the ONE line that already carries the count — the same line
# `verdict_class()` parses, so the class and the severity can never be read from different places.
# ⛔ PARSED WITH PARAMETER EXPANSION, NOT WORD SPLITTING (the round-4 rule above): `set -- $line`
# globs against the repo's cwd, and this value decides whether a push is authorised.
finding_severity() {
  local rest="${1:-}" tok _p3=0
  case "$rest" in ISSUES*) rest="${rest#ISSUES}" ;; *) printf 'BLOCKING'; return 0 ;; esac
  while [ -n "$rest" ]; do
    rest="${rest#"${rest%%[![:space:]]*}"}"          # strip the leading blanks (no `tr`, no splitting)
    [ -n "$rest" ] || break
    tok="${rest%%[[:space:]]*}"
    rest="${rest#"$tok"}"
    # ⛔ A BLOCKING RANK ANYWHERE IN THE TOKEN IS BLOCKING (fresh-context review of #4241, P2).
    # Judging only the first two characters FAILED OPEN on a punctuation-joined enumeration —
    # `ISSUES 2 P3,P1`, `P3/P1`, `P3-P1`, `P3+P2` all read as ADVISORY, so a real P1/P2 finding set
    # got NO fixer. A reviewer listing ranks on one line in file order is a plausible emission, and
    # this is the direction that must never fail: the fixer is withheld, the head reads NEEDS-REVIEW,
    # and the PR loops (or parks) with a blocking defect unfixed.
    # ⛔ ANY SINGLE-DIGIT RANK THAT IS NOT `P3` IS BLOCKING (fresh review of #4241, P1). Testing only
    # `P1`/`P2` IGNORED a rank outside that pair: `ISSUES 2 P0 P3` derived ADVISORY, so a P0
    # (security/data-loss) finding got NO fixer — the #4241 harm exactly one severity class up. `P0`
    # outranks P1, and `P4`-`P9` are ranks this gate never emits, so both fail CLOSED; `P30` is not a
    # rank at all (a digit follows the two-character prefix) and stays blocking via the default.
    # ⛔ AND IT MUST BE TOKEN-SHAPED, NOT A BARE SUBSTRING (second cycle of that review, P2): a
    # substring test also matched a NEGATED mention (`P3 (no P1s)`), which left a P3-only review
    # blocking — the #4241 harm intact. A rank followed by a non-alnum or end-of-token keeps the
    # punctuation-joined forms (`P3,P0`, `P3/P1`) blocking while `P1s` / `P10` demote nothing.
    # ⛔ AND IT CARRIES THE SAME LEFT BOUNDARY AS THE `P3` TEST (fresh review of #4241, P3 —
    # MEASURED). Without it an ALNUM-GLUED token (`xP1`, `2P1`, `9P2`) matched here while
    # `lane-merge.sh::log_verdict_is_advisory` — whose rule is `(^|[^alnum])P<digit>([^alnum]|$)` —
    # did not, so `ISSUES 2 P3 xP1` was BLOCKING for the producer and ADVISORY for the lane: 98 of
    # 1848 wider-token shapes, 0 the other way. The direction was the safe one (a fixer
    # over-authorised on a contrived token, never withheld), but `P1s` already establishes that an
    # alnum-glued rank is NOT a rank, and one shape on both sides is what makes the parity rows
    # mean something. `(P0)`, `**P1**`, `P3,P0`, `P3/P1` all still match: a boundary is not an anchor.
    if [[ "$tok" =~ (^|[^[:alnum:]])[Pp][0-24-9]([^[:alnum:]]|$) ]]; then printf 'BLOCKING'; return 0; fi
    # ⛔ THE `P3` TEST HAS THE SAME SHAPE AS THE BLOCKING TEST ABOVE (fresh review of #4241, P3 —
    # MEASURED). Anchoring it at the token START was the ONE asymmetry left in this function: a token
    # where `P3` sits behind a non-space separator (`ISSUES 2,P3`, `ISSUES: 2-P3`, `ISSUES 2/P3`,
    # `ISSUES 2 (P3`) was never recognised as a rank at all, so it fell to the fail-closed default
    # BLOCKING and a cosmetic-only review still authorised a PUSH — the #4241 harm, one verdict-line
    # shape wide. `lane-merge.sh::log_verdict_is_advisory` scans with a boundary, so the two readers
    # disagreed on 28 of 240 separator×rank shapes; 0 after this line. Reading it by ONE rule now, the
    # boundary on BOTH sides keeps `P30` (a digit follows) and `P1s` (an alnum follows) outside the
    # rank class while `**P3**`, `(P3)`, `P3:`, `P3.` and `-P3` all match.
    if [[ "$tok" =~ (^|[^[:alnum:]])[Pp]3([^[:alnum:]]|$) ]]; then _p3=1; fi
  done
  if [ "$_p3" = 1 ]; then printf 'ADVISORY'; else printf 'BLOCKING'; fi
}

# [revbudget:begin]
# ── ONE (PR, HEAD) REVIEW BUDGET, SHARED WITH THE CONTROLLER (agent-infra#2971) ────────────────
# `state/reviewdisp-<PR>` = "<head> <n>". It is the SAME record `orch-loop.sh`'s [reviewdisp] block
# keeps: the controller writes it when it dispatches a review ORDER for a (PR, head), and this file
# spends it when a reviewer run produces nothing usable. Two arms, ONE book — before this the
# controller's dispatch budget and this file's retry budget were separate files
# (`reviewdisp-<PR>` / `reviewcount-<PR>`), so "we already tried review twice at this head" was
# visible to neither: the controller could dispatch against a head this file had already given up on,
# and this file could re-open a head the controller had parked.
# ⛔ NO DOUBLE COUNT. A controller dispatch already spends the attempt (`REV_PAID=1` travels in the
# spawn command). Only a path with NOBODY counting above it — `chain-<N>`, `fix-one.sh`, a hand run —
# spends on this side. Counting both would halve a budget that was already measured as tight, which
# is over-blocking dressed as safety.
rev_budget_file() { printf '%s/state/reviewdisp-%s\n' "$O" "$PR"; }
rev_budget_read() { # -> "<head> <n>" (n is coerced: it feeds -ge and $(( + 1 )))
  local f h="" n=0
  f="$(rev_budget_file)"
  if [ -f "$f" ]; then read -r h n < "$f" 2>/dev/null || true; fi
  is_limit "${n:-}" || n=0
  printf '%s %s\n' "${h:-}" "$n"
}
rev_budget_spend() { # -> "<n> already|spent|unwritable"; rc 1 when the write failed
  local rec now_h="" n=0
  rec="$(rev_budget_read)"; n="${rec##* }"; now_h="${rec% *}"
  [ "${now_h:-}" = "${HEAD:-}" ] || n=0
  if [ "${REV_PAID:-0}" = "1" ]; then printf '%s already\n' "$n"; return 0; fi
  n=$(( n + 1 ))
  # ⛔ THE WRITE MUST BE ABLE TO FAIL LOUDLY. A `|| true` here would make the bound best-effort: the
  # count would read 0 for ever and this file would buy a fresh PAID review every cycle with no cap
  # ever reached and no line saying the record failed — the same class orch-loop.sh's [reviewdisp]
  # block refuses at its own write.
  printf '%s %s\n' "${HEAD:-}" "$n" > "$(rev_budget_file)" 2>/dev/null \
    || { printf '%s unwritable\n' "$n"; return 1; }
  # ⛔ THE PR'S CUMULATIVE REVIEW ROUND IS **NOT** BUMPED HERE (#3441). It was, in the first draft, and
  # a fresh review caught the defect: this function runs only on the NO-VERDICT paths, so a review that
  # produced a verdict never counted and the per-PR ceiling was inert for exactly the reviews that
  # converge. The round counts REVIEWER RUNS and is bumped once at the review's ingress, above — see
  # the note there. Left as a pointer so the next lane does not "restore" the increment here.
  printf '%s spent\n' "$n"
}
# [revbudget:end]

# review_abandoned_record — the EXIT recorder for a review attempt that ended with NO verdict
# (agent-infra#2971, requirement 3). Fires from the EXIT trap, so TERM/INT/`exit N`/an unexpected
# death after the reviewer started all reach it; it is INERT unless this process actually ran a
# reviewer (`REV_STARTED`) and never wrote a terminal record for it (`REV_RECORDED`), and it refuses
# when the run DID produce a verdict — a CLEAN that failed to RECORD is its own failure, already
# named by the park paths, and calling it "no verdict" would be a false statement in the reason a
# human reads. Without this, `merge-10213`'s log simply stopped at 23:30 and nothing counted it.
review_abandoned_record() {
  local rc=$? cls spent n mode why
  [ "${REV_STARTED:-0}" = "1" ] || return 0
  [ "${REV_RECORDED:-0}" = "1" ] && return 0
  [ -n "${HEAD:-}" ] || return 0
  cls="$(verdict_class "${LAST:-}")"
  [ "$cls" = "NO-VERDICT" ] || return 0
  why="the reviewer run ENDED WITHOUT a CLEAN/ISSUES marker (exit rc=$rc, last line [${LAST:-<none>}]) — counted as a failed attempt, never as silence"
  spent="$(rev_budget_spend)" || mode=unwritable
  n="${spent%% *}"; mode="${spent##* }"
  is_limit "${n:-}" || n=0
  MAX_REVIEW_TRIES="${MAX_REVIEW_TRIES:-3}"
  is_limit "$MAX_REVIEW_TRIES" || MAX_REVIEW_TRIES=3
  if [ "${mode:-}" = "unwritable" ]; then
    echo "[merge $PR] $why, but $(rev_budget_file) CANNOT BE WRITTEN — the (PR,head) review cap cannot be kept, so this head is PARKED rather than re-reviewed (a counter that cannot be written is not a bound)" >> "$L.log"
    park "$why. state/reviewdisp-$PR could not be written, so MAX_REVIEW_TRIES cannot bound this head: make $O/state writable (rm -rf a stray directory named reviewdisp-$PR), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
    return 0
  fi
  if [ "$n" -ge "$MAX_REVIEW_TRIES" ]; then
    echo "[merge $PR] NEEDS-REVIEW: $why — review attempts at head=$HEAD are EXHAUSTED ${n}/${MAX_REVIEW_TRIES}, PARKED" >> "$L.log"
    # ⛔ ADVISORY-AWARE (fresh review of #4241, P2). This is the SECOND park path that reaches an
    # advisory head, and it is not a hypothetical one: the advisory design deliberately PRESERVES
    # `reviewdisp-<PR>` (a cosmetic verdict does not move the head, so the per-head bound is the only
    # thing bounding re-reviews), which makes an advisory head exactly the head that sits at
    # MAX_REVIEW_TRIES — and a reviewer that then dies abnormally lands HERE, on the reason that says
    # "nothing was reviewed here" and names a reviewer budget for a review that produced a usable
    # P3-only verdict. "Accept the nits" also needs the bound cleared, or the un-park command below
    # re-parks on the very next cycle (the NO-VERDICT arm's own lift command removes reviewdisp).
    if [ -f "$O/state/advisory-$PR-$HEAD" ]; then
      park "$why. Review attempts at head=$HEAD are exhausted (${n}/${MAX_REVIEW_TRIES}, counted once across the controller's dispatch and this run). ⛔ BUT THIS HEAD ALREADY CARRIES A P3-ONLY (COSMETIC) VERDICT: $O/state/advisory-$PR-$HEAD was written by a run that DID produce one, so no signed marker is missing and the reviewer's budget is not the remedy — no fixer is authorised either way (an advisory authorises nothing, and a cosmetic push moves the head and invalidates the signed record). A human decides: act on the cosmetic findings and push (a push changes the head key and re-arms the budget), or accept the nits and lift the bound: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '$O/state/reviewdisp-$PR'"
    else
      park "$why. Review attempts at head=$HEAD are exhausted (${n}/${MAX_REVIEW_TRIES}, counted once across the controller's dispatch and this run), so nothing was reviewed here and no signed marker can be minted. Fix the reviewer's budget/cap (REVIEW_TIMEOUT) or its output format; a push re-arms it, or: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '$O/state/reviewdisp-$PR'"
    fi
    rm -f "$O/state/needsreview-$PR-"* 2>/dev/null || true
    return 0
  fi
  touch "$O/state/needsreview-$PR-$HEAD" 2>/dev/null || echo "[merge $PR] $why, and needsreview-$PR-$HEAD WAS NOT WRITTEN (the controller reads this head as NEEDS-REVIEW by ABSENCE, so the remedy is unchanged; report.sh under-counts it)" >> "$L.log"
  echo "[merge $PR] NEEDS-REVIEW: $why — attempt ${n}/${MAX_REVIEW_TRIES} spent at this head; the remedy is another REVIEW" >> "$L.log"
  return 0
}

# review_state_record <class> [<severity>] — write the state marker the CONTROLLER acts on, at
# $HEAD. `<severity>` is `finding_severity()`'s answer for the same verdict line and defaults to
# BLOCKING; only the literal `ADVISORY` demotes (agent-infra#4241).
# ⛔ NO-VERDICT IS BOUNDED AND KEYED ON THE HEAD. A reviewer that never returns a verdict must not
# buy an unbounded succession of PAID reviews (the #1717 class, one input over): MAX_REVIEW_TRIES
# (default 3) parks the head with a reason that names the truth — nothing was reviewed, so no signed
# marker can be minted and no fixer can help — and a new push re-arms it. The count is per HEAD, the
# same shape fixcount uses, so a push never inherits the previous head's attempts.
review_state_record() {
  local cls="${1:-}" sev="${2:-BLOCKING}" rc_n=0 _spent="" _spmode=""
  [ -n "${HEAD:-}" ] || return 0
  # ⛔ THE SEVERITY IS AN ALLOW-LIST, NEVER WHATEVER THE CALLER PASSED (agent-infra#4241). Only the
  # literal `ADVISORY` (what `finding_severity()` prints for a P3-only finding set) demotes the
  # marker; every other value — empty, a typo, a rank the helper never emits — is BLOCKING. A gate
  # that fails open on an unknown severity is the same defect as one that fails open on an unknown
  # check conclusion.
  # ⛔ THE ALLOW-LIST IS THE `if` AT THE ADVISORY ARM, NOT A NORMALISING LINE BESIDE IT (fresh review
  # of #4241, P3 — MEASURED). This used to carry `[ "$sev" = "ADVISORY" ] || sev="BLOCKING"`, a line
  # that could be DELETED with no change to any of the three assertions that named it: the arm tests
  # `[ "$sev" = "ADVISORY" ]`, so every other value already fell to the blocking path. The inert
  # normaliser is gone rather than left as a decoy for the next reader — `sev` is compared in exactly
  # one place and never printed.
  # ⛔ ONE MARKER PER PR, NOT PER (PR, HEAD) (review round 1, P2). An older head's stale-evidence
  # marker is not a fact about THIS head, and nothing swept it: the controller writes one on every red
  # cycle, so with the per-head name alone the `needsreview-*` population only ever GREW — a counter
  # that climbs and never falls is the false instrument report.sh's line would publish ("the count of
  # open PRs stalled on stale evidence stays at 0" could never read 0 again). Prune the PR's other
  # heads here, where the current state is known, so the marker set always describes NOW.
  case "$cls" in
    ISSUES)
      # ⛔ ONE FINDINGS MARKER PER PR, NOT PER HEAD (review round 7, P3). Nothing deleted an old-head
      # `needsfix-*`, so a PR that collected findings at five heads kept five markers for its whole
      # life (inert — both readers are head-keyed — but the docs claim they are replaced, and a state
      # directory that accumulates is how an operator stops trusting it).
      # ⛔ THE TWO REVIEW BUDGETS ARE *NOT* PRUNED HERE (fresh-context review of #4241, P2),
      # because the ADVISORY arm returns below and a cosmetic verdict never moves the head. Pruning
      # `reviewdisp-<PR>` there zeroed the per-head re-review budget on every cycle, so
      # `review_disp_decide` answered `ALLOW 0` forever at an unchanged head and the SAME P3 verdict
      # was re-reviewed until the much coarser per-PR `MAX_REVIEW=10` ran out — the bound that exists
      # for "a review at an unchanged head" (MAX_REVIEW_TRIES) was INERT on exactly this path. The
      # blocking arm still resets both at its tail, where it is correct: its fixer PUSHES, and a push
      # re-arms the budget by changing the key.
      # ⛔ AN ADVISORY MUST NOT SUPERSEDE A SAME-HEAD FINDINGS VERDICT (fresh review of #4241, P2 —
      # the forbidden direction). The prune below is UNCONDITIONAL and the advisory arm runs AFTER it,
      # so a second review at an UNCHANGED head that disagreed DOWNWARDS deleted the
      # `needsfix-<PR>-<HEAD>` marker another reviewer had already written for that very head — the
      # sole thing that authorises a fixer (`orch-loop.sh::review_gate_state`) — and replaced it with
      # an `advisory-*` record asserting "P3-ONLY findings at head=H", which is FALSE at that head.
      # Two fresh-context reviewers disagreeing on rank for one diff is the NORMAL case
      # (`MAX_REVIEW_TRIES` exists for it), and only the LOWER opinion survived; the P1 was never
      # repaired. This is the same event the NO-VERDICT arm already ruled on one arm down — a weaker
      # artifact does not supersede a findings verdict at the same head — so the marker is read
      # BEFORE the prune and restored by the advisory arm, never demoted.
      local _prior_needsfix=0
      [ -f "$O/state/needsfix-$PR-$HEAD" ] && _prior_needsfix=1
      rm -f "$O/state/needsfix-$PR-"* "$O/state/needsreview-$PR-"* "$O/state/advisory-$PR-"* 2>/dev/null || true
      # ⛔ A P3-ONLY FINDING SET IS AN ADVISORY, NOT A FIXER AUTHORISATION (agent-infra#4241). The
      # marker above is the SOLE thing that authorises a fixer (`orch-loop.sh::review_gate_state`),
      # so writing it for a cosmetic finding authorises a PUSH — and the push moves the head, which
      # invalidates the signed review record by design. Measured on tortoise 2026-11-25: three
      # consecutive fix commits on #14623, each one cosmetic, each one throwing away a certified
      # ~5,000-line review; #14645 went `ai-review-gate=pass` → red BECAUSE a fixer pushed to a green
      # PR. The finding is not lost: it is recorded in `state/advisory-<PR>-<head>`, which is what the
      # controller reads before it parks the head (and what tells a human why). ⛔ NOTHING SWEEPS IT:
      # the marker has no consumer that acts on the findings, so do not claim a "later sweep" picks
      # them up — acting on a P3 is a human decision, named as one at the park. This branch
      # deliberately writes NOTHING a fixer reads.
      if [ "$sev" = "ADVISORY" ]; then
        # ⛔ A FINDINGS MARKER AT THIS SAME HEAD WINS (fresh review of #4241, P2). Restore it and
        # write NO advisory record: the advisory's own text ("P3-ONLY findings at head=H") would be a
        # false statement about a head a reviewer already reported a P1/P2 on, and its effect — no
        # fixer — is exactly the harm #4241 exists to prevent, in reverse.
        if [ "$_prior_needsfix" = "1" ]; then
          if touch "$O/state/needsfix-$PR-$HEAD" 2>/dev/null; then
            echo "[merge $PR] ADVISORY at head=$HEAD does NOT supersede the FINDINGS already recorded at this head — keeping NEEDS-FIX (a fixer is still the remedy); no advisory record written, no re-review budget consumed" >> "$L.log"
          else
            echo "[merge $PR] a FINDINGS marker existed at head=$HEAD and the advisory refused to demote it, but it COULD NOT BE RESTORED — the controller decides by a FILE TEST, so this head falls to the re-record arm (another REVIEW), never to a fixer" >> "$L.log"
          fi
          return 0
        fi
        if printf '%s\n' "P3-ONLY findings at head=$HEAD (cosmetic) — advisory, NO fixer is authorised" > "$O/state/advisory-$PR-$HEAD" 2>/dev/null; then
          echo "[merge $PR] ADVISORY: the reviewer's findings at head=$HEAD are P3-ONLY (cosmetic) — recorded as advisory; NO fixer is authorised and no push is caused" >> "$L.log"
        else
          # The controller decides by a FILE TEST and reads an absent blocking marker as
          # NEEDS-REVIEW, so a failed advisory write leaves the PR in the SAFE state (no fixer).
          echo "[merge $PR] ADVISORY at head=$HEAD but the advisory MARKER WAS NOT WRITTEN — the controller reads this head as NEEDS-REVIEW by ABSENCE (fail-closed), so no fixer is authorised either way" >> "$L.log"
        fi
        # A usable verdict either way: a P3-only verdict is never counted as a reviewer that produced
        # nothing. ⛔ WHAT THIS ARM RESETS, EXACTLY (fresh review of #4241, P3 — the comment here
        # claimed the blocking arm's `reviewdisp` reset, which this arm deliberately does NOT do): the
        # markers are pruned by the `rm` above, and the per-head REVIEW BUDGET is LEFT STANDING. That
        # is the whole point — the head does not move on a cosmetic verdict, so `reviewdisp-<PR>` is
        # the only thing bounding re-reviews at it (MAX_REVIEW_TRIES). The blocking arm resets it
        # because its fixer PUSHES and the new head re-arms the count by changing the key.
        return 0
      fi
      # ⛔ AND A FAILED MARKER WRITE IS REPORTED AS WHAT IT IS (kept from main's #8602 port): the
      # controller decides with a FILE TEST (`[ -f $O/state/needsfix-<PR>-<head> ]`), so a marker that
      # did not land sends the PR to the RE-RECORD arm — a fresh review — and never to a fixer. A log
      # line claiming "a fixer is authorised" over a missing file would have an operator believe the
      # findings were handed to a repair lane while the PR sat waiting for another review.
      if touch "$O/state/needsfix-$PR-$HEAD" 2>/dev/null; then
        echo "[merge $PR] NEEDS-FIX: the reviewer reported findings at head=$HEAD — a fixer is authorised" >> "$L.log"
      else
        echo "[merge $PR] NEEDS-FIX at head=$HEAD but the needsfix MARKER WAS NOT WRITTEN — the controller decides by a FILE TEST, so this PR is NOT handed to a fixer: it falls to the re-record arm, i.e. another fresh review" >> "$L.log"
      fi
      # ⛔ A USABLE VERDICT RESETS THE VERDICT-LESS COUNTER (review round 10, P2). The counter bounds
      # CONSECUTIVE runs that produced no verdict; a reviewer that DID produce one — here, findings —
      # restarts the count. Without this, N-1 timeouts before a findings verdict still parked the head
      # on the next timeout, with a reason claiming "a fixer has no findings to act on" at a head that
      # HAD findings (and, after a verified CLEAN, claiming nothing was reviewed at all).
      # ⛔ AND THE SHARED REVIEW BUDGET, ON THE SAME ARGUMENT (agent-infra#2971): a usable verdict —
      # findings here, a verified CLEAN in review_state_clear — is what re-arms the count, because the
      # count bounds CONSECUTIVE verdict-less attempts at a head.
      rm -f "$O/state/reviewcount-$PR" "$O/state/reviewdisp-$PR" 2>/dev/null || true
      return 0 ;;
    NO-VERDICT)
      # ⛔ A VERDICT-LESS RUN DOES NOT SUPERSEDE A FINDINGS VERDICT AT THE SAME HEAD (review round 6,
      # P3). Nothing was pushed, so a run that produced no verdict carries no information about the
      # head — yet this branch used to DELETE `needsfix-<PR>-<head>` and then park with a reason saying
      # "nothing was reviewed at this head", which is false for a PR a reviewer had already reported
      # findings on. Keep NEEDS-FIX (a fixer is still the remedy), spend no re-review budget, and
      # leave exactly one state for the PR.
      if [ -f "$O/state/needsfix-$PR-$HEAD" ]; then
        rm -f "$O/state/needsreview-$PR-"* 2>/dev/null || true
        echo "[merge $PR] no usable verdict at head=$HEAD, but FINDINGS are already recorded here — keeping NEEDS-FIX (a fixer is still the remedy); no re-review budget consumed" >> "$L.log"
        return 0
      fi
      MAX_REVIEW_TRIES="${MAX_REVIEW_TRIES:-3}"
      is_limit "$MAX_REVIEW_TRIES" || MAX_REVIEW_TRIES=3
      # ⛔ THE COUNT IS THE SHARED (PR, HEAD) RECORD, NOT A PRIVATE ONE ([revbudget] above). The
      # controller's dispatch and this run are the same book, so the number in the reason below is the
      # number the controller's own REVIEW-CAP will read.
      _spent="$(rev_budget_spend)"; _spmode="${_spent##* }"; rc_n="${_spent%% *}"
      is_limit "${rc_n:-}" || rc_n=0
      if [ "${_spmode:-}" = "unwritable" ]; then
        # A counter that cannot be written is not a bound. Say so and stop, rather than re-buy.
        park "the reviewer produced NO usable verdict at head=$HEAD (last line was [${LAST:-<empty>}]), and $(rev_budget_file) CANNOT BE WRITTEN — MAX_REVIEW_TRIES cannot bound this head, so it is parked instead of re-reviewed. Make $O/state writable (rm -rf a stray directory named reviewdisp-$PR), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
        echo "[merge $PR] NEEDS-REVIEW: no usable verdict at head=$HEAD and the (PR,head) review budget CANNOT BE WRITTEN — PARKED (an unwritable counter is not a bound)" >> "$L.log"
        rm -f "$O/state/needsreview-$PR-"* 2>/dev/null || true
        return 0
      fi
      # ⛔ PRUNE EVERY BRANCH, NOT JUST THE WRITE BRANCH (review round 5, P2). The park branch below
      # removed only the marker AT the parked head, so a superseded marker at another head survived and
      # satisfied neither of report.sh's attributions (its head ≠ parked-<PR>, so it was not read as
      # "parked", while the PR was ALSO counted by the `parked (needs a human)` line) — one PR in two
      # queues with two different remedies, the round-3/4 defect one branch over.
      # ⛔ AND THE OTHER HEADS' FINDINGS MARKERS GO WITH IT (review round 9): the same-head marker was
      # already excluded by the early return above, so only INERT old-head ones remain — leaving them is
      # the growth the sibling markers no longer have, and it makes "replaced at a new head" false.
      # ⛔ THE SAME-HEAD ADVISORY IS *NOT* EXCLUDED BY THAT EARLY RETURN (review round 6, P2 — MEASURED).
      # The early return guards `needsfix-<PR>-<HEAD>` only, so at a head whose verdict was P3-ONLY a
      # later verdict-less run deleted `advisory-<PR>-<HEAD>` — the record of a review that DID happen —
      # and then parked with "the reviewer produced NO usable verdict … Nothing was reviewed at this
      # head", which is false, and with the reviewer-budget remedy, which is the wrong remedy (the
      # remedy is to act on the nits or accept them). Read the marker before the prune and restore it
      # after, exactly as the blocking arm does for its own same-head marker.
      local _prior_advisory=0
      [ -f "$O/state/advisory-$PR-$HEAD" ] && _prior_advisory=1
      rm -f "$O/state/needsreview-$PR-"* "$O/state/needsfix-$PR-"* "$O/state/advisory-$PR-"* 2>/dev/null || true
      if [ "$_prior_advisory" = "1" ]; then
        printf '%s\n' "P3-ONLY findings at head=$HEAD (cosmetic) — advisory, NO fixer is authorised" > "$O/state/advisory-$PR-$HEAD" 2>/dev/null \
          || echo "[merge $PR] a P3-only verdict existed at head=$HEAD and the advisory could not be re-written — the head falls to the re-record arm (another REVIEW), never to a fixer" >> "$L.log"
      fi
      if [ "$rc_n" -ge "$MAX_REVIEW_TRIES" ]; then
        # ⛔ THE REASON NAMES THE LINE IT REJECTED (review round 7, P3). `parkreason-<PR>` is the only
        # ⛔ AND IT NAMES THE SHARED BOOK (agent-infra#2971): the count is the controller's dispatch
        # budget as well as this file's, so "3 times" now means three review attempts at this head by
        # ANY arm — never this file's private tally sitting beside an untouched controller budget.
        # in-band remedial signal a human sees, and "a final line that was neither CLEAN nor ISSUES"
        # cannot distinguish a reviewer hit by its wall clock from one that printed an off-spec line.
        # ⛔ ADVISORY-AWARE (review round 6, P2): with a same-head advisory still standing, "Nothing was
        # reviewed at this head" and the reviewer-budget remedy are both false — a usable P3-only
        # verdict WAS produced, and the remedy is a human decision on the nits, not a bigger budget.
        if [ "$_prior_advisory" = "1" ]; then
          _nv_reason="the reviewer produced NO usable verdict at head=$HEAD ${rc_n} time(s); last line was [${LAST:-<empty>}]. ⛔ BUT THIS HEAD ALREADY CARRIES A P3-ONLY (COSMETIC) VERDICT: $O/state/advisory-$PR-$HEAD was written by a run that DID produce one, so the reviewer is not the problem and its budget is not the remedy. No fixer is authorised (an advisory authorises nothing, and a cosmetic push moves the head and invalidates the signed record). A human decides: act on the cosmetic findings and push (a push changes the head key and re-arms the budget), or accept the nits and lift the bound — ${_spent} stays at the cap otherwise and the head re-parks on the next cycle: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR' '$O/state/reviewdisp-$PR'"
        else
          _nv_reason="the reviewer produced NO usable verdict at head=$HEAD ${rc_n} time(s); last line was [${LAST:-<empty>}]. Nothing was reviewed at this head, so no signed marker can be minted and a fixer has no findings to act on. Fix the reviewer's budget/cap (REVIEW_TIMEOUT) or its output format, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
        fi
        park "$_nv_reason"
        echo "[merge $PR] NEEDS-REVIEW: no usable verdict ${rc_n}/${MAX_REVIEW_TRIES} at head=$HEAD — PARKED (a fixer is never authorised for a head nobody reviewed)" >> "$L.log"
        return 0
      fi
      touch "$O/state/needsreview-$PR-$HEAD" 2>/dev/null || echo "[merge $PR] NEEDS-REVIEW at head=$HEAD but the needsreview MARKER WAS NOT WRITTEN — the controller will read this head as NEEDS-REVIEW by ABSENCE (fail-closed), so the remedy is unchanged; report.sh's stale-evidence count will under-count it" >> "$L.log"
      echo "[merge $PR] NEEDS-REVIEW: no usable verdict at head=$HEAD (${rc_n}/${MAX_REVIEW_TRIES}) — the remedy is another REVIEW; no fixer is authorised" >> "$L.log"
      return 0 ;;
  esac
}

# review_state_clear — the head now carries VERIFIED, signed evidence, so it is no longer in
# stale-evidence state. ⛔ CALL IT ONLY AFTER THE MARKER VERIFIED, never after a bare rc=0 (#2132
# review round 1): `record-review.sh` returning 0 is not evidence — the arm below proves the signed
# marker is in the body before this runs, and the suite pins that ORDER (a clear placed above the
# `marker_ok` guard would let a failed record read as a satisfied head).
review_state_clear() {
  [ -n "${HEAD:-}" ] || return 0
  # ⛔ AND IT CLEARS THE FINDINGS STATE AT THAT HEAD TOO (review round 6, P2). A CLEAN verdict with a
  # verified marker is the LATEST verdict at this head, so a `needsfix-<PR>-<head>` left by an earlier
  # ISSUES run at the SAME head is false — and `review_gate_state()` reads only that marker, so keeping
  # it authorised a fixer for a head whose reviewer had just said CLEAN (reachable whenever the first
  # fixer spawn was blocked by slots/load and the re-record came back CLEAN).
  # ⛔ AND THE SPEND RECORD GOES WITH IT (review round 7, P2). `fixspend-<PR>-<head>` exists for ONE
  # purpose: to authorise `refund_bailed_fixer` to restore the findings state at that head. Once the
  # clear declares that state superseded, keeping the spend record lets a later bail at the same head
  # MINT a `needsfix` marker at a head with a signed CLEAN marker — the exact fixer-without-findings
  # failure this issue exists to close, one round trip later.
  # ⛔ AND THE VERDICT-LESS COUNTER, BECAUSE THAT RUN WAS NOT VERDICT-LESS (review round 10, P2).
  # The SHARED (PR, head) review budget — `reviewdisp-<PR>`, the same record the controller spends on
  # dispatch (agent-infra#2971; it was `reviewcount-<PR>` before the two books became one) — bounds
  # CONSECUTIVE runs that produced no usable verdict; this one produced one (the signed marker just
  # verified), so it restarts. Keeping it parked a head on the next timeout
  # after two earlier timeouts, with a reason claiming nothing had been reviewed at a head whose
  # review had in fact completed — a park (a human) bought by a run that never failed.
  # ⛔ AND THE CUMULATIVE REVIEW-ROUND BUDGET, BECAUSE THE LOOP IT BOUNDED IS OVER (#3441). A CLEAN
  # verdict is the loop ENDING, so the rounds the PR spent getting here must not be carried into its
  # next, unrelated round of work — the per-PR ceiling exists to bound a loop that is NOT converging,
  # and this one converged. Kept separate from `reviewdisp` above, which restarts for a different
  # reason (the run that just ended was not verdict-less — it produced the signed marker).
  # ⛔ AND THE ADVISORY RECORD GOES WITH IT (agent-infra#4241). A verified CLEAN is the LATEST verdict
  # at this head, so a P3-only advisory left by an earlier review here is superseded — keeping it
  # would leave a state file asserting findings that the signed record contradicts.
  rm -f "$O/state/needsreview-$PR-"* "$O/state/needsfix-$PR-$HEAD" "$O/state/advisory-$PR-$HEAD" "$O/state/fixspend-$PR-$HEAD" "$O/state/transportrefund-$PR-"* "$O/state/revtransportrefund-$PR-"* "$O/state/reviewcount-$PR" "$O/state/reviewdisp-$PR" 2>/dev/null || true
  # A CC_OWED run did no reviewer work, so a revbail marker it wrote is an owed refund for the
  # controller's pre-booked attempt — never erase it on the way to the merge path.
  if [ "${CC_OWED:-0}" != "1" ]; then
    rm -f "$O/state/revbail-$PR-"* 2>/dev/null || true
  fi
  # ⛔ THE BOOK IS REMOVED WITH `rm -rf`, NOT `rm -f` (fresh review of #3441, P2). Both readers treat a
  # NON-REGULAR book as corruption (`-e`, coerced to 999999999), and a stray DIRECTORY at this path is
  # the corruption this tree's own remedies name — so the CLEAN-verdict clear is the last automatic exit
  # from that state, and `rm -f` on a directory fails (`Is a directory`, rc=1) with every site swallowing
  # it. Measured: with `rm -f` the directory SURVIVES the clear and the PR stays parked at
  # `rounds=999999999/10` for ever, with the printed remedy unable to clear it either.
  rm -rf "$O/state/reviewround-$PR" 2>/dev/null || true
  echo "[merge $PR] NEEDS-REVIEW cleared: signed evidence verified at head=$HEAD" >> "$L.log"
  return 0
}

case "$LAST" in
  CLEAN*)
    # ⛔ INITIALISED AT THE TOP OF THE ARM, because the park remedies below expand both under
    # `set -u` and one of the two paths now reaches them without a reviewer comment at all.
    URL=""; CID=""
    if [ "${CC_OWED:-0}" = "1" ]; then
      # ── 2) NOTHING TO MINT: the record (and its signed marker) ALREADY exist at this head ──
      # The block at 0b re-bound the record to the CURRENT head before choosing this path, so the
      # recorder has already posted the marker this check exists to protect, and there is no
      # reviewer comment to cite (no reviewer ran). Step 2 is therefore SKIPPED — but the marker
      # guard BELOW is not: a record on this box is not what the rail/gate reads, and the whole
      # point of the guard is not to trust a local file.
      echo "[merge $PR] no reviewer comment to cite and no record to mint — the record at head=$HEAD is the evidence, and its SIGNED body marker is verified next" >> "$L.log"
      REV_RECORDED=1
    else
    URL="$(printf '%s' "$LAST" | grep -oE 'https?://[^ ]+' | head -1)"
    CID="$(printf '%s' "$URL" | grep -oE '[0-9]+$')"
    echo "[merge $PR] evidence comment id=${CID:-?} url=$URL" >> "$L.log"
    if [ -z "${CID:-}" ]; then
      # The reviewer said CLEAN but named no comment, so there is no artifact to sign — the gate can
      # NEVER go green at this head. Park it: the pre-fix bare `exit 2` left no marker, so the loop
      # re-paid for a fresh review every cycle (#1717).
      park "reviewer reported CLEAN but posted no comment URL — no evidence artifact to sign, so ai-review-gate can never go green at this head. The comment usually EXISTS (the reviewer posts it before the verdict): find it on PR #$PR and record it by hand (record-review.sh $PR $HEAD clean $OR --evidence comment:<id> --expect-head $HEAD), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
      echo "[merge $PR] ABORT: no comment id" >> "$L.log"; exit 2
    fi
    # ── 2) record the review (writes the signed marker into the PR body) ──
    # ⛔ #2572 — PIN THE RECORD TO THE HEAD THE REVIEWER READ. The `--expect-head` pin is the
    # recorder's only defence against its #2982 carry arm re-binding a `clean` to the LIVE head when
    # the reviewed diff happens to be unchanged (tortoise#9492). This lane pays for a review of `$HEAD`
    # (up to REVIEW_TIMEOUT, PAID) and every check above is a statement about `$HEAD`; without the pin
    # the one call that MINTS the record could attest a different revision than the one that was read.
    # `$HEAD` is already required to be a full 40-hex sha before the paid step (the #1717 guard above),
    # so the pin is always STATABLE here; the recorder itself fails closed (exit 3) when it cannot
    # CHECK the pin, so an unverifiable pin can never record.
    REC_OUT="$(mktemp "${TMPDIR:-/tmp}/merge-$PR-record.XXXXXX" 2>/dev/null || true)"
    [ -n "$REC_OUT" ] || REC_OUT=/dev/null
    # ⛔ THE FALLBACK ABOVE MAY ALIAS A REAL DEVICE, so every removal goes through ONE guarded point.
    # An unguarded `rm -f "/dev/null"` is reachable here (mktemp fails on a full/unwritable TMPDIR and
    # REC_OUT becomes the sentinel) and as root it DELETES THE DEVICE NODE — measured on Linux — leaving
    # the cell running with no /dev/null; unprivileged it degrades to an unsilenced permission error on
    # the controller's stderr. This is the defect class scripts/orchestrator-harness/refresh-candidates.sh
    # already records for its own sentinel ("an unguarded `rm -f` on an exit path then deletes THE DEVICE
    # NODE (silently refused for an unprivileged user, destructive for root)"), and cells commonly run
    # as root, so the guard lives in the helper rather than at each of the three call sites.
    rec_out_cleanup() {
      case "${REC_OUT:-}" in '' | /dev/null) return 0 ;; esac
      rm -f "$REC_OUT" 2>/dev/null || true
    }
    "$RECORDER" "$PR" "$HEAD" clean "$OR" --evidence "comment:$CID" --expect-head "$HEAD" >"$REC_OUT" 2>&1
    rc=$?
    cat "$REC_OUT" >> "$L.log" 2>/dev/null || true
    echo "[merge $PR] record-review rc=$rc" >> "$L.log"
    if [ $rc -ne 0 ]; then
      # ⛔ THE RECORDER HAS **TWO** EXIT-3 REFUSALS THAT NAME THE PIN, WITH OPPOSITE REMEDIES (P2, fresh
      # review of PR #2988). Keying on the FLAG's presence — `grep -q -- '--expect-head'`, which is
      # what shipped — merges them, because both arms print the flag:
      #   * record-review.sh:2884 `--expect-head: the PR head is <live>, NOT the <pin> you named`
      #     ⇒ the head genuinely MOVED inside the window between the review and the record. The verdict
      #       is intact and its subject moved, so a FRESH review at the new head is owed, and advising a
      #       hand re-record (the generic arm below) would carry a stale verdict onto a head nobody read.
      #   * record-review.sh:3029 `--expect-head: could not verify the PR head against <pin>`
      #     ⇒ the pin could not be CHECKED: a transient gh/API failure (403 secondary rate limit, 5xx,
      #       expired token; the #784 population) left the PR's live head unreadable. THE HEAD DID NOT
      #       MOVE, and the artifact this lane just paid for is still valid AT this head — so the remedy
      #       is to RE-TRY THE RECORD, not to park with a fresh PAID review (REVIEW_TIMEOUT = 1800 s)
      #       owed, which is the #1717 shape this file fights everywhere else.
      # So classify on the PRODUCER'S OWN WORDS. `tests/review-pr/run.sh` §A3(5) greps record-review.sh
      # for both literals, so a reword on either side turns CI RED instead of silently re-grading.
      PIN_MOVED_LIT='--expect-head: the PR head is '
      PIN_UNCHECKABLE_LIT='could not verify the PR head against'
      if [ $rc -eq 3 ] && grep -qF -- "$PIN_MOVED_LIT" "$REC_OUT" 2>/dev/null; then
        rec_out_cleanup
        park "the PR head MOVED between the review and the record at head=$HEAD — record-review.sh REFUSED the --expect-head pin (rc=3) rather than attest a head the reviewer never read; its refusal in the log names both shas. The review artifact exists for the REVIEWED head only, so a FRESH review at the new head is owed (a hand re-record would carry a stale verdict)."
        echo "[merge $PR] ABORT: head moved before the record — refusing to bind a stale verdict" >> "$L.log"; exit 3
      fi
      if [ $rc -eq 3 ] && grep -qF -- "$PIN_UNCHECKABLE_LIT" "$REC_OUT" 2>/dev/null; then
        rec_out_cleanup
        park "record-review.sh could NOT CHECK the --expect-head pin at head=$HEAD (rc=3) — the recorder could not READ the PR's live head, i.e. a gh/API TRANSPORT failure (secondary rate limit, 5xx, expired token), NOT a moved head and NOT a reason to re-review: the review this lane paid for is still the artifact for $HEAD. NOTHING was recorded. Re-run the RECORD once gh is healthy (record-review.sh $PR $HEAD clean $OR --evidence comment:$CID --expect-head $HEAD — idempotent at this head), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
        echo "[merge $PR] ABORT: pin unverifiable (gh/API) — record retry owed, no re-review" >> "$L.log"; exit 3
      fi
      rec_out_cleanup
      # No signed marker exists, so the gate cannot pass and the PR cannot merge. The pre-fix
      # `exit 3` left no marker at ALL, so the next cycle saw an unmarked FAILED:ai-review-gate and
      # spawned another fresh (paid) review — forever (#1717). Park, and name the failing rc.
      park "record-review.sh failed rc=$rc at head=$HEAD — the signed marker is NOT in the PR body, so the loop would re-pay for a fresh review every cycle. Re-record by hand (record-review.sh $PR $HEAD clean $OR --evidence comment:$CID --expect-head $HEAD), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
      echo "[merge $PR] ABORT: record failed" >> "$L.log"; exit 3
    fi
    # the recorder's output is already in `$L.log`; the temp file is only here so THIS call's
    # refusal can be classified without a stale match from an earlier cycle.
    rec_out_cleanup
    fi  # ── step 2 only (the evidence-comment read + the record mint) ────────────────────────────
    # ⛔ THE GUARD'S REMEDY CITES THE REVIEWER'S COMMENT, AND IT IS COMPUTED **AFTER** THE BRANCH
    # (fresh review of #3037, P2). `CID` is populated INSIDE the paid arm above, so the first version
    # — which computed this at the top of the `CLEAN*)` arm — froze it to the placeholder on BOTH
    # arms: the paid path printed `--evidence comment:<the reviewer comment id on PR #N>` while the
    # real id sat in `$CID` two lines further down, turning a pasteable remedy into one that cannot
    # work on exactly the arm (#1717's best-effort marker post) a human hits most. Here the paid path
    # has `$CID` and the carry path has none by construction — NO REVIEWER RAN, so there is no
    # comment to cite and the placeholder names what to look for instead. ⛔ ONE definition for both
    # arms: two definitions is how a value and its guarantee drift apart.
    CIDHINT="${CID:-<the reviewer comment id on PR #$PR>}"
    # ⛔ THE REMEDY'S RECORD CALL DIFFERS BY PATH, BECAUSE THE PRECONDITION DOES (fresh review of
    # #3037, P3-4). `marker_how` used to say "If the reviewer's comment exists, record it by hand (…
    # --evidence comment:$CIDHINT …)" on BOTH paths — but on the carry path NO REVIEWER RAN (:1469-
    # :1480 is the whole point), so that conditional's premise is false and the remedy sends a human
    # hunting a comment id that cannot exist. `parkreason-<PR>` is this file's "only remedy a human
    # sees in-band" and :1651-
    # :1654 names this exact class: "A park whose reason names a call that was never made sends the
    # human at the wrong tool." So the sentence is BRANCHED, not reworded — one recipe cannot serve
    # both, which is the same reasoning `marker_lead` below already uses.
    if [ "${CC_OWED:-0}" = "1" ]; then
      RECORD_RECIPE="no review was ordered this cycle, so there is NO reviewer comment to cite and a hand re-record with --evidence cannot be assembled — the record that covered head=$HEAD on this box did it WITHOUT a marker in the body. Provision AI_REVIEW_GATE_KEY on this box and re-run the merge so the recorder's own post can sign, or run a review at this head and record it (record-review.sh $PR $HEAD clean $OR --evidence comment:<the reviewer comment id on PR #$PR> --expect-head $HEAD)"
      RERECORD_RECIPE="the record at this head was re-minted on this box and its marker is either absent or not signed with this box's key, and no reviewer ran, so there is no comment to cite. Provision AI_REVIEW_GATE_KEY and re-run the merge so the recorder can sign, or run a review at this head and record it (record-review.sh $PR $HEAD clean $OR --evidence comment:<the reviewer comment id on PR #$PR> --expect-head $HEAD)"
    else
      RECORD_RECIPE="the recorder's evidence post is best-effort and skips silently when the body read or PATCH fails, or gh/repo is unavailable, so ai-review-gate can never go green at this head and the loop would re-pay for a fresh review every cycle. If the reviewer's comment exists, record it by hand (record-review.sh $PR $HEAD clean $OR --evidence comment:$CIDHINT --expect-head $HEAD)"
      RERECORD_RECIPE="re-record the review at this head so a freshly signed marker is appended (record-review.sh $PR $HEAD clean $OR --evidence comment:$CIDHINT --expect-head $HEAD)"
    fi
    # ⛔⛔ THE SIGNED-MARKER GUARD BELOW IS **OUTSIDE** THE `CC_OWED` BRANCH, AND THAT IS LOAD-BEARING
    # (fresh review of #3037, P1-4). The recovery block at 0b may skip exactly ONE step — the PAID
    # review — and it says so in three places (the 0b block header, the 1b block header, and this
    # arm's own comment above): a record on THIS BOX is not what the rail/gate reads. The first
    # version of this fix closed the branch AFTER this guard, so a carried record skipped the guard
    # too and landed on the strength of a local file while the printed guarantee said the opposite —
    # measured (probe: `head` carry, clean record at head, PR body with NO marker): the rail was
    # reached and nothing was parked. The populations that reach it are real, not theoretical: a body
    # edit REPLACES the body and the recorder only APPENDS its marker, so any "edit the PR body"
    # after recording (the repo's own AGENTS.md warns about exactly that) leaves the record on the box
    # and no marker in the body.
    # ⛔ `rc=0` IS NOT PROOF THE SIGNED MARKER REACHED THE PR BODY (#1717, fail-open).
    # record-review.sh posts the marker into the PR body BEST-EFFORT and never fails the record, so
    # it has reachable rc=0 paths with NO post at all: the body GET failed ("evidence post skipped;
    # record still saved"), the body PATCH failed ("could not post review evidence … record still
    # saved"), or gh is missing / the repo is undetectable ("the ai-review-gate required check will
    # fail until evidence is posted manually"). Trusting rc=0 there means the gate can NEVER go
    # green, the `gate != SUCCESS` arm below exits 4 WITHOUT a park, and the controller re-spawns a
    # fresh PAID review every cycle — the exact #1717 loop, one state over. So verify the artifact
    # the gate actually reads: the SIGNED marker for THIS head in the PR body. Absence (or an
    # unsigned marker, which the gate also rejects) is the same terminal failure as a non-zero rc.
    # ⛔ AND THE SHAPE IS NOT EVIDENCE EITHER — THE SIGNATURE MUST BE VERIFIED (#784, same class).
    # The PR body is ATTACKER-WRITABLE, so `sig=[0-9a-f]{64}` on its own is satisfied by a forged
    # `sig=<64 hex>` line: this check would read green while no signed marker exists, the gate could
    # never go green at this head, and the `gate != SUCCESS` arm below would exit 4 WITHOUT a park —
    # the #1717 paid loop, reopened by the very artifact the check reads. A PR or an agent can defeat
    # it, which is a category-A bypass by this repo's own A/B test. record-review.sh made exactly
    # this argument for its own carry-forward arm (:1174-1180) and verifies the HMAC over the marker
    # text; this is the SAME computation, duplicated for the reason `cloud-cell-bringup.sh:57` gives
    # for its own duplication — these are cell scripts pushed standalone onto a cell, with no library
    # to source (that citation is deliberate: the rationale is NOT in record-review.sh).
    LIVE_HEAD="$(gh pr view "$PR" --repo "$OR" --json headRefOid --jq .headRefOid 2>/dev/null)"
    # record-review.sh re-binds a carried record to the LIVE head, so the artifact is keyed to the
    # head the gate will judge; fall back to the reviewed head when that read itself fails.
    [ -n "$LIVE_HEAD" ] || LIVE_HEAD="$HEAD"
    # The signing KEY is resolved exactly as record-review.sh resolves it (env first, then the key
    # file). An ABSENT key is its OWN terminal cause, not a missing post: with no key the recorder
    # posts an UNSIGNED marker, which the gate also rejects — so the park must say so rather than
    # blame the post.
    MARK_KEY="${AI_REVIEW_GATE_KEY:-}"
    # ⛔ THE SIGNING KEY IS READ WITH A BUILTIN, NOT `cat` (round-26 review, P2). This key is what verifies
    # the marker two dozen lines down; a shimmed `cat` supplies a key of the lane's choosing, so a marker
    # the lane signed itself passes `verify_any_marker` and "the PR body is not a trust boundary" becomes a
    # tautology. A key file is a file read, not a seam.
    if [ -z "$MARK_KEY" ] && [ -f "$HOME/.pi/agent/.ai-review-gate-key" ]; then
      MK=""; IFS= read -r MK < "$HOME/.pi/agent/.ai-review-gate-key" || true; MARK_KEY="$MK"
    fi
    MARK_KEY="$(printf '%s' "$MARK_KEY" | tr -d '[:space:]')"
    # Candidates come from the LIVE PR (body + admitted comments), bound to this PR/repo/LIVE_HEAD;
    # each candidate line is still verified below before it counts as evidence.
    MARK_CAND="$(_m1_live_marker_lines "$LIVE_HEAD" 2>/dev/null || true)"
    # ⛔ EVERY candidate line is verified, and ANY one may satisfy the guard — NOT just the first.
    # record-review.sh APPENDS its marker, so a body can carry an EARLIER shape-matching line for
    # this same head (one signed under a key that has since rotated, or left by a body edit) sitting
    # BEFORE the line that is valid now. First-match-wins would reject the body on that stale line
    # and PARK a head `ai-review-gate` itself reads GREEN: fail-closed, but a stranded merge whose
    # printed remedy (unpark, re-record, retry) parks identically, because the recorder appends
    # rather than replaces. Widening the SEARCH cannot admit a forgery — a forged line simply fails
    # every check — so this restores the pre-hardening width without weakening the property.
    # A pipeline's exit status is the FUNCTION's own status, so this needs no subshell-safe state.
    verify_any_marker() { # verify_any_marker <key> — candidate lines on stdin
      local line txt sig exp
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        # The signer signs the marker text UP TO (excluding) ` sig=`, and `${line% sig=*}` strips
        # from the LAST occurrence — which the `sig=[0-9a-f]{64}$` anchor guarantees is the
        # signature separator. `command openssl` bypasses an exported shell function, exactly as
        # record-review.sh does.
        txt="${line% sig=*}"; sig="${line##* sig=}"
        exp="$(printf '%s' "$txt" | command openssl dgst -sha256 -hmac "$1" 2>/dev/null | awk '{print $NF}' || true)"
        if [ -n "$exp" ] && [ "$sig" = "$exp" ]; then return 0; fi
      done
      return 1
    }
    marker_ok=0; marker_why=""; marker_how=""
    # ⛔ THE KEY AND THE TOOL ARE CHECKED BEFORE THE CANDIDATE LIST, because on the box this park is
    # for they are what is actually broken. With no key, or with no openssl, the local recorder
    # cannot SIGN — record-review.sh posts an UNSIGNED marker (no `sig=` at all) and exits 0 — so the
    # anchored pattern finds NOTHING, and a candidate-first order would report that absence as a
    # failed EVIDENCE POST. That names the wrong cause and prescribes a remedy that cannot work.
    # ⛔ AND EACH ARM CARRIES ITS OWN REMEDY (`marker_how`), for the same reason. The recorder
    # resolves the key and the tool exactly as this worker does, so "record it by hand" cannot fix
    # either of the first two arms — it re-posts an unsigned marker from the same box and parks
    # identically. `parkreason-<PR>` is the only remedy a human sees in-band.
    if [ -z "$MARK_KEY" ]; then
      marker_why="NO AI_REVIEW_GATE_KEY is available here (env or \$HOME/.pi/agent/.ai-review-gate-key), so no marker on this PR body can be verified — and the recorder on this box could not have signed one either, because an unsigned marker is one ai-review-gate rejects"
      marker_how="Provision the key for the WORKER's environment (a cell sources keys.env with 'set -a', so check it survives into the tmux environment the worker runs in), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
    elif ! command -v openssl >/dev/null 2>&1; then
      # The recorder signs with the same `command openssl`, so on this box the marker is unsigned
      # (or was signed on ANOTHER box); either way THIS box cannot verify it.
      marker_why="openssl IS NOT INSTALLED on this box, so the recorder here could not have signed a marker and no marker on this PR body can be verified"
      marker_how="Install openssl (a hard dependency of this path — the recorder signs with it and this worker verifies with it), then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
    elif [ -z "$MARK_CAND" ]; then
      # ⛔ THIS ARM HAS **TWO** CAUSES AND ONLY ONE OF THEM IS SERVED BY A HAND RE-RECORD (P3, fresh
      # review of PR #2988). `marker_why` names `$LIVE_HEAD` — the head the GATE reads — but the
      # remedy below records at `$HEAD`, the head this lane REVIEWED. Those are the same head when the
      # post simply failed, and they are NOT when the head moved between the mint (`$HEAD`, the sha
      # record-review.sh was handed) and the `LIVE_HEAD` read a few lines above:
      #   * same head  ⇒ the recorder's best-effort evidence post did not land. The comment exists and
      #     a hand re-record at `$HEAD` IS the remedy — and the `--expect-head "$HEAD"` pin verifies,
      #     because the PR's live head is that same sha.
      #   * head moved ⇒ the marker is absent for `$LIVE_HEAD` because it was minted for `$HEAD`. The
      #     old remedy cannot work: it names `$HEAD`, and the pinned recorder now REFUSES it (rc=3,
      #     "the PR head is <live>, NOT the <pin> you named") — the pin turned a working instruction
      #     into one that provably fails, and re-recording at `$LIVE_HEAD` instead would attest a head
      #     no review has read. A FRESH review at `$LIVE_HEAD` is owed, exactly as the two rc=3 arms
      #     above reason. Discriminated rather than reworded, because one remedy cannot serve both.
      if [ "${HEAD}" != "${LIVE_HEAD}" ]; then
        # ⛔ THIS TEXT WAS PATH-AGNOSTIC AND ASSERTED THE PAID PATH ON BOTH (fresh review of #3037,
        # P2-1). On `CC_OWED=1` THIS RUN MINTED NOTHING AND PAID NOTHING — the record was minted by an
        # earlier run, possibly on another box (the whole premise of #2872) — so "this run's mint"
        # and "the record this lane paid for" were false, and the prescribed remedy ("a FRESH review
        # at head=$LIVE_HEAD is owed, not a carry") sent an operator to buy the 20-40 minute review
        # this PR exists to avoid. A head that merely MOVED is exactly `carry`/`carry-patch`:
        # `record-review.sh:1991` says "Do NOT re-review and do NOT mint a fresh record: land it" and
        # `:2006` says "re-record at the current head … do NOT run a review cycle". Reachable from the
        # carry path whenever a push lands between the early HEAD read and this guard's LIVE_HEAD read
        # (the window is a `--check-carry` plus possibly one CC_RETRY_SECS sleep) — the #2132 class:
        # a park whose reason names a call that was never made, or names the wrong one.
        if [ "${CC_OWED:-0}" = "1" ]; then
          marker_why="NO signed marker for head=$LIVE_HEAD is in the PR body — the head MOVED while this run was deciding whether a review was owed (the carried record covers head=$HEAD, which is no longer the PR head)"
          marker_how="no review was ordered this cycle, so nothing was paid and there is no fresh verdict to record. A moved head over an UNCHANGED artifact is a CARRY, not a re-review: re-run the merge for this PR and the block's own check-carry/re-record arm re-binds the record at the new live head at no cost — and if the artifact genuinely changed with the head, that same arm answers 'fresh' and a review is ordered THEN, on evidence rather than on a guess. Do not record this by hand at head=$LIVE_HEAD: that would attest a revision no review has read. Then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
        else
          marker_why="NO signed marker for head=$LIVE_HEAD is in the PR body — the head MOVED after this run's mint: the record was minted for head=$HEAD, which is no longer the PR head"
          marker_how="the record this lane paid for is for head=$HEAD and can never satisfy a gate that reads head=$LIVE_HEAD. Re-recording it by hand CANNOT work: the --expect-head pin refuses it (record-review.sh: 'the PR head is $LIVE_HEAD, NOT the $HEAD you named'), and minting at head=$LIVE_HEAD instead would attest a revision no review has read. So a FRESH review at head=$LIVE_HEAD is owed, not a carry — run the merge again for this PR once head=$LIVE_HEAD is the tree to land, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
        fi
      else
        marker_why="NO signed marker for head=$LIVE_HEAD is in the PR body"
        marker_how="$RECORD_RECIPE, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
      fi
    elif printf '%s\n' "$MARK_CAND" | verify_any_marker "$MARK_KEY"; then
      marker_ok=1
    else
      marker_why="NO marker for head=$LIVE_HEAD in the PR body VERIFIES against its signature — the PR body is not a trust boundary, so a forged, re-keyed or unsigned line is NOT evidence (#784)"
      marker_how="$RERECORD_RECIPE, then: rm -f '$O/state/parked-$PR' '$O/state/parkreason-$PR' '$O/state/parkorigin-$PR'"
    fi
    if [ "$marker_ok" -ne 1 ]; then
      # ⛔ THE LEAD CLAUSE NAMES THE PATH, because the two paths fail here for different reasons and
      # the pre-fix text described only the paid one on both. A park whose reason names a call that
      # was never made sends the human at the wrong tool — the #2132 class, one layer up.
      if [ "${CC_OWED:-0}" = "1" ]; then
        marker_lead="no review was ordered this cycle (a clean record already covers head=$HEAD on this box), and the signed marker ai-review-gate reads is not verifiably there"
      else
        marker_lead="record-review.sh returned rc=0, but the signed marker ai-review-gate reads is not verifiably there"
      fi
      park "$marker_lead: $marker_why — $marker_how"
      echo "[merge $PR] ABORT: $marker_why" >> "$L.log"; exit 3
    fi
    # The head now carries VERIFIED, signed evidence (the guard above proved the marker is in the
    # body and that its signature verifies), so the controller's stale-evidence state for it is no
    # longer true — and report.sh counts exactly those (agent-infra#2132). This call MUST stay BELOW
    # the guard: a clear above it would let a bare rc=0 read as a satisfied head.
    review_state_clear
    REV_RECORDED=1   # a terminal record exists for this run; the EXIT recorder must stay inert
    # ── 3a) RAIL MODE: there is no review gate to wait for (agent-infra#1825) ──
    # This repo's merge authority is its rail, which is WHY we dropped out of the rail branch to
    # mint the evidence: polling `$REVIEW_GATE` here would wait 15 minutes for a check that does
    # not exist on this repo and then abort at exit 4 for a head whose evidence is now in place.
    # The rail asserts safety itself — it re-reads the head's WHOLE check surface, including the
    # `pipeline-compliance` run the record's body edit just re-triggered — and refuses on a
    # genuine failure, which is the same guarantee a gate wait would give, plus the rail's tree
    # analysis. So hand over without the wait.
    if [ "${MERGE_VIA:-gate}" = "rail" ]; then
      echo "[merge $PR] evidence minted at head=$HEAD — handing the merge to the rail rather than waiting on a review gate this repo does not require (agent-infra#1825)" >> "$L.log"
      rail_attempt
    fi
    # ── 3) wait for the REPO'S review gate to go green (read the LATEST check row) ──
    # Reached only in `gate` mode, so this repo DOES require the gate. The NAME is an input
    # (agent-infra#1764): it was the literal `ai-review-gate`, which is tortoise's name. The jq
    # filter previously hardcoded it inside a single-quoted expression; gh's --jq takes no --arg,
    # so the name travels via the environment and is selected in python (never spliced into a jq
    # program, where a name containing a quote would change the program).
    #
    # ⛔⛔ THREE CONDITIONS, THREE VERDICTS — AND AN EMPTY `gate=` IS NEVER PRINTED (agent-infra#2596).
    # The pre-#2596 loop read `gh pr checks | python3` with BOTH stderr streams sent to /dev/null and
    # printed whatever came back. Three unrelated conditions therefore landed in the log as the same
    # empty string, thirty times, and then as `ABORT: gate= (not green)` after 15 minutes:
    #   (a) the READ FAILED — auth, a non-repo cwd (#2182), the shim chain answering nothing (#2320),
    #       or a rate-limit band whose refusal `gh-limit` names ON STDERR (gh-core-floor /
    #       gh-core-exhausted, #2448). The datum never existed, and `2>/dev/null` deleted the only
    #       line that said why. That is the #2448 defect class, whose scope was orch-loop.sh and
    #       lander.sh — this site was not in it.
    #   (b) the read SUCCEEDED but no row is named `$REVIEW_GATE`. GitHub does not report a
    #       `workflow_call` job under its bare job name: it renders `<caller> / <job>`. MEASURED on
    #       this repo (`gh pr checks 2567 --json name,state`: `ci / lint`, `ci / typecheck`,
    #       `ci / unit-test`, `ci / script-validate`) and on tortoise PR #9827 (`agent-infra-ci / lint`,
    #       `agent-infra-ci / typecheck`). An exact `== n` match can never fire when the GATE's row
    #       carries that prefix, so on such a repo the worker spends the whole window on a green gate.
    #       ⚠️ HONEST SCOPE, measured rather than assumed: in the fleet's CURRENT state the required
    #       gate is reported PLAINLY (tortoise's required set is `pricing-artifact docs test-isolation
    #       license-surface legal-e2e python-ci-gate ai-review-gate`, and `gh pr checks` renders
    #       `ai-review-gate` unprefixed), so this arm is a GUARD for the reusable-workflow shape — it
    #       is NOT the cause of #2596's measured spin, which was the unreadable read in (a). It is
    #       still the right match rule, because a gate moved behind a `workflow_call` would otherwise
    #       be silently unmergeable, and #2596 exists to stop silent — and the normalisation is not
    #       invented: it is the one the rail already applies.
    #   (c) the row exists but is not finished (`QUEUED`/`IN_PROGRESS`), OR does not exist YET because
    #       the run has not started. That is a WAIT. The old loop had no notion of one: it re-read
    #       30 times and called the answer "not green" — the same line a genuinely red gate produced.
    # The three are now classified apart and each ends in its own line; a read that produced nothing
    # says WHY it produced nothing, because this is the one call whose silence is being interpreted.
    #
    # ⛔ THE NAME IS MATCHED THE WAY GITHUB NAMES CHECKS, AND ONLY THAT WAY: verbatim, or (fallback)
    # after stripping a `<caller> / ` prefix with `rsplit(" / ", 1)` — the SAME normalisation
    # `admin-merge.sh` applies to job names at its two re-run/parity sites (`:2431-2433`,
    # `:3269-3271`, "stripped of a reusable-workflow caller prefix (`<caller> / <called>`, which gh
    # renders for a `workflow_call` job)"). It is NOT a substring match: `REVIEW_GATE=compliance`
    # must never select `pipeline-compliance` — the round-12 review recorded exactly that substring
    # behaviour as a §5.1 bypass, and test-gates.sh pins it. A context name containing a space is
    # REPRESENTABLE and matched exactly first (agent-infra#4339 removed the refusal that used to
    # forbid it), so the suffix match below is a FALLBACK for the `<caller> / <job>` composite form,
    # never the only form that can name a spaced gate.
    #
    # ⛔ AND A WIDENED MATCH IS NEVER DECIDED BY ROW ORDER. Stripping the caller prefix means two
    # rows can canonicalise to the gate, so "the first one that matches" can take a green
    # `ci / unit-test` and discard a RED row explicitly named `unit-test` — a false PASS on the very
    # surface this arm made matchable, decided by the API's row order. EVERY row whose name is the
    # gate counts and the WORST state decides: that is the rule the controller applies in
    # orch-loop.sh (`all(v=="nonred" and c=="success" ...)`), so the two classifiers cannot disagree.
    # ⚠️ THE COST OF THAT, STATED PLAINLY: a SUPERSEDED row keeps the gate refused. When a re-run
    # leaves the earlier FAILURE in the payload (the cell adapter emits every attempt, unsorted and
    # un-deduped) the gate reads RED even though the newest attempt is green; the controller refuses
    # the same PR for the same reason, so this is the fleet's existing behaviour rather than a new
    # one, and the remedy is a new head or a re-run whose row replaces the old one — the verdict names
    # the STATE, so the operator can see which row is red. Supersession-aware reading needs a signal
    # no transport here provides (agent-infra#2625): two earlier attempts at it produced the false
    # PASSes above, so it is a decision, not a detail.
    # ⚠️ KNOWN DIVERGENCE, disclosed rather than hidden: orch-loop.sh's own classifier still matches
    # the gate name EXACTLY, so a `<caller> / <job>` gate reads PENDING/FAILED there and this worker is
    # reached only through the chain/fix/manual paths. Mirroring the normalisation in the controller is
    # a separate change to a separate classifier (filed as agent-infra#2617), not part of this fix.
    #
    # ⛔ A NOT-YET-CREATED CHECK IS A BOUNDED WAIT, NOT A SPIN TO ABORT, AND IT IS TWO CASES. A surface
    # that CARRIES checks but none named the gate is a name mismatch: it never resolves, so it gets its
    # own SMALLER bound (`GATE_ABSENT_TRIES`), and at that bound the verdict says NO-SUCH-CHECK and prints
    # what it WANTED and what the surface actually CARRIED. A surface that is EMPTY (no check row at all
    # for this head) is the CI not having started: that one is charged against the FULL CI window — it
    # resolves on its own, and refusing it early would refuse a gate that appears a minute later, which
    # the pre-#2596 loop did not do. Either reason is logged ONCE, on the first poll and on every change
    # of verdict — never 30 identical lines.
    #
    # ⛔ rc IS NOT A VERDICT (lander.sh's documented lesson): real `gh pr checks` exits 1 when a check
    # FAILED and 8 when checks are pending, while the REST shim exits 0. The PAYLOAD decides; rc is
    # carried into the refusal as a detail, never used to classify. An EMPTY payload is UNREADABLE,
    # never an empty check set (#2569/#2592).
    #
    # ⛔ THE TOTAL WAIT IS UNCHANGED BY DEFAULT: GATE_POLL_TRIES x GATE_POLL_SECS = 30 x 30s = 900s,
    # which is what `CLAIM_LEASE` above is sized for. The absent/unreadable bounds are EARLY EXITS
    # on counters inside that one loop, so raising them can never outlast the poll bound itself.
    # ⛔ ASSIGN THE DEFAULTS BEFORE VALIDATING THEM. `if ! is_limit "${X:-30}"; then X=30; fi` leaves X
    # UNSET when the caller supplied nothing — `is_limit "30"` passes and nothing is assigned — and
    # `set -u` then aborts the worker at the first `$(( X * … ))`. Caught by
    # cloud-cell-record-dep.test.sh (which supplies none of these tunables and reached the merge with
    # no GATE_POLL_SECS at all): a default that only exists inside a `${…:-}` expansion is not a
    # default, it is a bullet for the next reader.
    GATE_POLL_TRIES="${GATE_POLL_TRIES:-30}"
    GATE_POLL_SECS="${GATE_POLL_SECS:-30}"
    GATE_ABSENT_TRIES="${GATE_ABSENT_TRIES:-6}"
    GATE_READ_TRIES="${GATE_READ_TRIES:-3}"
    if ! is_limit "$GATE_POLL_TRIES"; then
      echo "[merge $PR] GATE_POLL_TRIES='${GATE_POLL_TRIES:-}' is not an integer in range — using 30 (the 30 x 30s wait CLAIM_LEASE is sized for)" >> "$L.log"
      GATE_POLL_TRIES=30
    fi
    if ! is_limit "$GATE_POLL_SECS"; then
      echo "[merge $PR] GATE_POLL_SECS='${GATE_POLL_SECS:-}' is not an integer in range (at most 9 digits) — using 30 (is_limit, not is_num: the interval is MULTIPLIED for the log line, so an unbounded value wraps it)" >> "$L.log"
      GATE_POLL_SECS=30
    fi
    if ! is_limit "$GATE_ABSENT_TRIES"; then
      echo "[merge $PR] GATE_ABSENT_TRIES='${GATE_ABSENT_TRIES:-}' is not an integer in range — using 6 (3 min: long enough for a slow workflow to create its row, short enough that a WRONG NAME is not paid for with the whole CI window)" >> "$L.log"
      GATE_ABSENT_TRIES=6
    fi
    if ! is_limit "$GATE_READ_TRIES"; then
      echo "[merge $PR] GATE_READ_TRIES='${GATE_READ_TRIES:-}' is not an integer in range — using 3 (a transient gh failure is retried, a dead transport is named)" >> "$L.log"
      GATE_READ_TRIES=3
    fi
    # A zero/absent poll budget would skip the loop entirely and leave the verdict empty — the exact
    # defect this block exists to remove — and the early-exit bounds are floored at 1 for the same
    # reason (0 would abort on the first poll, before the row could ever appear).
    [ "${GATE_POLL_TRIES:-0}" -ge 1 ] || GATE_POLL_TRIES=30
    [ "${GATE_ABSENT_TRIES:-0}" -ge 1 ] || GATE_ABSENT_TRIES=1
    [ "${GATE_READ_TRIES:-0}" -ge 1 ] || GATE_READ_TRIES=1

    gate_verdict=""; gate_line=""; gate_try=0; gate_absent=0; gate_unread=0; gate_last=""; gate_lastkind=""; gate_seen_empty=0
    gate_wait=$(( GATE_POLL_TRIES * GATE_POLL_SECS ))
    # ⛔ THE FALLBACK IS NOT `/dev/null` (review P2-2). It was, and the cleanup below then ran
    # `rm -f /dev/null` on the boxes where `mktemp` can fail AND the worker is root (a cloud cell with a
    # full/unwritable TMPDIR) — unlinking the device node, after which every later `>/dev/null` in the
    # fleet CREATES a regular file in devtmpfs and the harness runs on a corrupted /dev. A capture that
    # cannot be made is also not "no stderr": the verdict says so instead of claiming gh was silent.
    gate_errf="$(mktemp "${TMPDIR:-/tmp}/merge-$PR-gate.XXXXXX" 2>/dev/null || true)"
    gate_capture=1
    if [ -z "$gate_errf" ]; then
      # One non-mktemp fallback (a pid-suffixed path is unique per worker process); if THAT cannot be
      # written the capture is DEGRADED, and the verdict says so instead of claiming gh was silent.
      gate_errf="${TMPDIR:-/tmp}/merge-$PR-gate.$$"
      if ! : > "$gate_errf" 2>/dev/null; then gate_capture=0; gate_errf="/dev/null"; fi
    fi
    while [ "$gate_try" -lt "$GATE_POLL_TRIES" ]; do
      gate_try=$(( gate_try + 1 ))
      : > "$gate_errf" 2>/dev/null || true
      # ⛔ THE TWO STATEMENTS ARE DELIBERATELY SEPARATE: the payload is captured FIRST and its rc
      # kept, then classified. Feeding gh straight into python would make gh's documented
      # rc(1)=a check failed / rc(8)=checks pending indistinguishable from a broken read, and the
      # classifier would then be reading whatever survived the pipe.
      gate_raw="$(gh pr checks "$PR" --repo "$OR" --json name,state 2>"$gate_errf")"; gate_rc=$?
      gate="$(printf '%s' "$gate_raw" | GATE_NAME="$REVIEW_GATE" python3 -c '
import sys, json, os, re
want = (os.environ.get("GATE_NAME") or "ai-review-gate").strip()
# ⛔ EVERYTHING ECHOED INTO THE LOG GOES THROUGH `clean()` (review round 6 P2). `name` and `state` are
# TRANSPORT-CONTROLLED — a workflow name can be a YAML block scalar, and the cell gh chain (#2320) is
# hand-rolled — so a payload carrying `\n` forges a LINE in the merge log: a refused run logged
# `[merge 7] gate=SUCCESS (try 1)` through `saw=`, i.e. the record a human reads to decide whether to
# intervene positively claimed the gate was green. Control characters are collapsed to a space at this
# boundary, so no field can ever start a new line — and `saw=`/`last=` stay single-line for the same
# reason. (This is the same discipline the exception text below already applied.)
_CTRL = re.compile(r"[\x00-\x1f\x7f]+")
def clean(s):
    return _CTRL.sub(" ", str(s or "")).strip()
def canon(s):
    s = clean(s)
    if " / " in s:
        s = s.rsplit(" / ", 1)[1].strip()
    return s
raw = sys.stdin.read()
if not raw.strip():
    print("UNREADABLE the read produced no payload at all (empty response from gh pr checks)")
    raise SystemExit(0)
try:
    d = json.loads(raw)
except Exception as e:
    print("UNREADABLE the payload is not JSON (%s)" % str(e).replace("\n", " ")[:120])
    raise SystemExit(0)
rows = d if isinstance(d, list) else (d.get("check_runs") if isinstance(d, dict) else None)
if rows is None:
    # ⛔ A SCALAR PAYLOAD IS NOT AN EMPTY CHECK SET (review P2-1). `null` is what any jq-based
    # wrapper prints for a missing key, and a hand-rolled gh shim is exactly the chain #2320 measured —
    # classifying it as ABSENT reported condition (a) as condition (b) and told the operator to fix
    # the gate NAME, against the wrong bound.
    print("UNREADABLE the payload is not a check list (JSON %s)" % type(d).__name__)
    raise SystemExit(0)
if not isinstance(rows, list):
    print("UNREADABLE the payload carries no check list")
    raise SystemExit(0)
# ⛔ AN EMPTY SURFACE IS NOT A WRONG GATE NAME (review P2-1). `[]` means CI has not created a single
# check row for this head YET — the block header calls that a WAIT — so it must be charged against
# the CI window, not against the short "the gate name must be wrong" bound, and it must not inherit
# the remedy "waiting cannot help". The two facts get two tokens.
if not rows:
    print("EMPTY saw=<none: the check surface is empty>")
    raise SystemExit(0)
names = [clean(c.get("name")) for c in rows if isinstance(c, dict)]
# ⛔ A SURFACE WHOSE ROWS CARRY NO USABLE NAME IS MALFORMED, NOT A WRONG GATE NAME (review round 3
# P2-3). `[null]`, `["x","y"]` and `[{"name": null, …}]` all parse as a LIST, so they must not be
# reported as "the surface carried checks, but none is named this gate" — there was no row to name.
# Same class as the scalar payload above, one shape over: it is a TRANSPORT/shape failure.
if not any(names):
    print("UNREADABLE no row in the payload carries a usable name, so the check surface is malformed")
    raise SystemExit(0)
PEND    = ("IN_PROGRESS", "QUEUED", "PENDING", "WAITING", "REQUESTED", "EXPECTED")
NON_RED = ("CANCELLED", "STALE", "NEUTRAL", "SKIPPED")
def state_of(c):
    return clean(c.get("state")).upper()
def rank(s):
    # Allow-list polarity: 0 is the only green, and EVERY other conclusion is red — an unrecognised
    # or empty state must never fall through a gap (the merge-rail rule, applied here).
    if s == "SUCCESS": return 0
    if s in PEND:      return 2
    if s in NON_RED:   return 3
    return 4
cands = [c for c in rows if isinstance(c, dict) and canon(c.get("name")) == want]
if not cands:
    saw = "|".join([n for n in names if n][:12]) or "<none>"
    print("ABSENT want=%s saw=%s" % (want, saw))
    raise SystemExit(0)
# ⛔ NEVER FIRST-MATCH (review P1). Matching after stripping `<caller> / ` widens what can BE the gate,
# so `[{"ci / unit-test": SUCCESS}, {"unit-test": FAILURE}]` must not merge on the first row it sees:
# the explicitly-required `unit-test` row is RED there, and a first-match loop reports SUCCESS while
# discarding it — a FALSE PASS on the one surface this change made matchable at all, decided by the
# payload row order. So: EVERY row naming the gate is a candidate and the WORST one decides — the rule
# the controller applies in orch-loop.sh (`all(v=="nonred" and c=="success" ...)`), so the two cannot
# disagree. (Anything that DEDUPES rows — first-match, newest attempt per name, newest per
# (name, workflow) — was tried and defeated by the transport; see the block below.)
hit = None
for c in cands:
    # ⛔ WORST MATCHED ROW, AND NOTHING ELSE (final rule, review rounds 2-5). Every dedupe this loop
    # tried was defeated by the transport it runs on:
    #   · "first match" merged on a green `ci / unit-test` while a RED row named exactly `unit-test`
    #     was present — the verdict decided by the API row order (round 2);
    #   · "newest attempt per name" needed an orderable `startedAt`, and a QUEUED run carries `null`
    #     through the cell adapter and the Go zero time `0001-01-01...` through real gh, so an older
    #     pass won and the loop merged mid-re-run (round 4);
    #   · keying that on `(name, workflow)` cannot tell two JOBS apart: `workflow` is the app slug
    #     (`github-actions`) for every check run the cell adapter emits, and is EMPTY on real gh for
    #     non-Actions checks, so a green `compliance` row could still speak for a red `ci` one
    #     (round 5). `link`/run-id does separate them — but then the two attempts of one re-run separate too.
    # No row may be discarded, so none of that is needed: every row whose name is the gate counts and
    # the WORST state decides. That is the rule the controller already applies in orch-loop.sh
    # (`all(v=="nonred" and c=="success" ...)`), so the two classifiers cannot disagree, and it is
    # transport-independent — there is no field left to project, dedupe, sort or trust.
    if hit is None or rank(state_of(c)) > rank(state_of(hit)):
        hit = c
st = state_of(hit)
# ⛔ NAMED POLARITY, NOT A DENY-LIST (review P2-3). A non-green state is not automatically a
# FAILURE: `scripts/objective.py` records `NON_RED = {"cancelled", "stale"}` ("not green, but not
# evidence of failure") and neutral/skipped are non-red by the same allow-list rule. Labelling a
# CANCELLED gate "RED" sends an operator hunting a failing test for a superseded run. BOTH buckets
# still refuse — the distinction here is the WORDING of the verdict, never the abort.
if st == "SUCCESS":
    print("SUCCESS")
elif st in PEND:
    print("PENDING state=%s" % st)
elif st in NON_RED:
    print("NOTGREEN state=%s" % st)
elif not st:
    # Its own token: the row WAS found (so this is not a transport failure, and the UNAVAILABLE
    # wording "the read never produced a check surface" would be false here).
    print("ROWUNREADABLE the row named %s was found but carries no state field, so its polarity is unknown" % ("<" + clean(hit.get("name")) + ">"))
else:
    print("RED state=%s" % st)
' 2>>"$gate_errf")"; gate_pyrc=$?
      # The read's own words, for the one call whose silence is being interpreted (#2448). First
      # line only: the refusal this carries is `gh-core-floor remaining=<n> …` / `gh-core-exhausted
      # resets_in=<Nm>`, which is a single line, and a stack trace here would bury it.
      # ⛔ THE STDERR FIELD IS TRANSPORT-CONTROLLED TOO (review round 8 P2-2). Only `\r` used to be
      # dropped, so a shim writing ANSI escapes put `ESC[1A ESC[2K` into the log — `cat`ting it then
      # ERASES the line above and renders `[merge 7] gate=SUCCESS` for a refused merge. Same rule as
      # `clean()` on the payload: strip control characters at the boundary, not at each print site.
      gate_errline="$(head -n 1 "$gate_errf" 2>/dev/null | tr -d '\000-\010\013-\037\177' | tr -d '\r' | cut -c1-200)"
      if [ -n "$gate_errline" ]; then :
      elif [ "${gate_capture:-1}" = 1 ]; then gate_errline="<no stderr>"
      else gate_errline="<capture unavailable: no temp file could be created, so gh's stderr was NOT recorded>"
      fi
      if [ "$gate" != "SUCCESS" ]; then
        _pr_rc=0
        _pr_raw="$(gh api "repos/$OR/pulls/$PR" --jq '"\(.state // "")|\(.merged_at // "")|\(.head.sha // "")"' 2>/dev/null)" || _pr_rc=$?
        if [ "$_pr_rc" -eq 0 ] && [ -n "${_pr_raw:-}" ]; then
          case "$_pr_raw" in
            *$'\n'*) _pr_raw="" ;;
          esac
        fi
        if [ "$_pr_rc" -eq 0 ] && [ -n "${_pr_raw:-}" ]; then
          case "$_pr_raw" in
            *'|'*'|'*'|'*) ;;
            *'|'*'|'*)
              _pr_st=""; _pr_mt=""; _pr_hd=""
              IFS='|' read -r _pr_st _pr_mt _pr_hd <<< "$_pr_raw"
              if [ "${_pr_st:-}" = "closed" ] && [ -n "${_pr_hd:-}" ]; then
                if [ -n "${_pr_mt:-}" ]; then
                  gate_verdict=PR_MERGED
                  gate_line="gate=PR-MERGED (PR #$PR already MERGED externally at try $gate_try) — stopping gate poll cleanly"
                  break
                else
                  gate_verdict=PR_CLOSED
                  gate_line="gate=PR-CLOSED (PR #$PR closed without merge at try $gate_try) — stopping gate poll"
                  break
                fi
              fi ;;
          esac
        fi
      fi
      case "$gate" in
        SUCCESS)
          gate_verdict=SUCCESS; gate_line="gate=SUCCESS (try $gate_try)"; break ;;
        RED\ state=*|NOTGREEN\ state=*)
          # ⛔ NOT GREEN DOES NOT ABORT EARLY, DELIBERATELY. The pre-#2596 loop waited the whole window
          # on a non-green gate, and that wait is not pointless: a re-run (a peer lane, `fix-one.sh`,
          # the CI daemon) can flip the same row green mid-window, and aborting on the first sighting
          # would turn that into a re-paid review next cycle. So the observation is RECORDED (and
          # logged once, as a TRANSITION line that says polling continues) while the poll window is
          # unchanged; the terminal verdict is emitted once, after the loop, only if the row never
          # turns green. The abort DIRECTION is identical to the pre-#2596 code.
          # ⛔ THE WORDING CARRIES THE POLARITY (review P2-3): `RED` only for a conclusion the repo's
          # own allow-list calls red; a CANCELLED/STALE/NEUTRAL/SKIPPED row is NON-RED and not
          # evidence of a failing test, so it says NOT GREEN instead of sending an operator hunting one.
          case "$gate" in
            RED\ state=*)      gate_kind=RED ;;
            *)                  gate_kind=NOTGREEN ;;
          esac
          # ⛔ RECORDED, NOT LATCHED (review round 7 P2-1). This used to assign `gate_line` here, and
          # nothing ever cleared it — so a gate RED at try 1 and QUEUED (a re-run in flight) at the
          # bound still ended with "RED … refusing (a red gate does not turn green by being polled
          # longer)", the opposite of the last observation and a contradiction of the transition line
          # printed two lines later. The terminal line is built BELOW from the LAST observation,
          # exactly as the EMPTY/ABSENT arms already required.
          gate_redkind="$gate_kind"; gate_redstate="${gate#* state=}"; gate_redtry="$gate_try"
          if [ "$gate_last" != "$gate_kind-$gate" ]; then
            echo "[merge $PR] gate=${gate#* state=} (${gate_kind} at try $gate_try) — still polling: a re-run can flip this row, so the window is unchanged; the abort is taken when it expires" >> "$L.log"
            gate_last="$gate_kind-$gate"; gate_lastkind="$gate_kind"
          fi
          gate_unread=0; gate_absent=0 ;;
        ABSENT\ want=*)
          gate_unread=0; gate_seen_empty=0
          gate_absent=$(( gate_absent + 1 ))
          if [ "$gate_absent" -ge "$GATE_ABSENT_TRIES" ]; then
            gate_verdict=ABSENT; gate_line="gate=NO-SUCH-CHECK ${gate#ABSENT } (absent on all $gate_absent poll(s), bound ${GATE_ABSENT_TRIES}) — the surface carried checks, but none is named this gate, so waiting cannot help; want= must match a row in saw= (a reusable-workflow job is reported as '<caller> / <job>', and want= must be the job name)"; break
          fi
          if [ "$gate_last" != "$gate" ]; then
            echo "[merge $PR] gate=NOT YET CREATED ${gate#ABSENT } (waiting, $gate_absent/$GATE_ABSENT_TRIES) — a not-yet-created check is a WAIT, not a failure" >> "$L.log"
            gate_last="$gate"; gate_lastkind=ABSENT
          fi ;;
        EMPTY*)
          # ⛔ THE CI HAS NOT STARTED FOR THIS HEAD — a WAIT, so it is the POLL bound that governs it,
          # not the short "your gate name is wrong" bound (review P2-1). The pre-#2596 code waited the
          # whole window here; charging an empty surface against GATE_ABSENT_TRIES would refuse at
          # ~150 s a gate that appears at ~240 s — a refusal this change invented.
          gate_unread=0; gate_absent=0; gate_seen_empty=1
          if [ "$gate_last" != "$gate" ]; then
            echo "[merge $PR] gate=NOT YET CREATED want=$REVIEW_GATE (the check surface is EMPTY at try $gate_try) — CI has created no check row for this head yet; a not-yet-created check is a WAIT, not a failure, so the full $GATE_POLL_TRIES poll(s) / ${gate_wait}s window applies" >> "$L.log"
            gate_last="$gate"; gate_lastkind=EMPTY
          fi ;;
        PENDING\ state=*|UNREADABLE*|ROWUNREADABLE*|CLASSIFIERFAIL*)
          # An unparseable/absent payload counts against its OWN bound; a check that is merely
          # still running counts against the poll bound (it IS the CI wait this loop exists for).
          # Both counters are CONSECUTIVE: a parsed verdict proves the transport works, so a blip
          # before it must not be charged against a later one (#2593's lesson).
          # NOTE: any non-EMPTY verdict proves CI has produced a surface, so `gate_seen_empty` clears.
          gate_seen_empty=0
          case "$gate" in
            PENDING*) gate_kind=PENDING; gate_absent=0; gate_unread=0 ;;
            *) gate_kind=UNREADABLE; gate_unread=$(( gate_unread + 1 )); gate_absent=0 ;;
               # ⛔ THE READ BOUND DOES NOT END THE RUN (review round 7 P2-2). It used to `break`, so
               # three failed reads ended the wait at ~90 s — while the transient it retries is named
               # by this worker's OWN fixture, `gh-core-floor … resets_in=4m`, which clears at ~240 s.
               # The pre-#2596 loop rode that out inside its window; breaking early turned it into a
               # refusal, and step 1 re-runs a PAID review on every re-dispatch. The counter now only
               # drives the wording; if the read is still failing when the window expires, the terminal
               # verdict is UNAVAILABLE (built below).
          esac
          if [ "$gate_last" != "$gate" ] || [ "$gate_kind" != "$gate_lastkind" ]; then
            case "$gate_kind" in
              PENDING) echo "[merge $PR] gate=PENDING ${gate#PENDING } (try $gate_try) — CI is still running; waiting up to $GATE_POLL_TRIES poll(s) / ${gate_wait}s" >> "$L.log" ;;
              *) case "$gate" in
                   ROWUNREADABLE*) echo "[merge $PR] gate=UNREADABLE rc=$gate_rc read='${gate#ROWUNREADABLE }' stderr=$gate_errline (try $gate_try/$GATE_READ_TRIES) — the row was found but has no state to read; retrying" >> "$L.log" ;;
                   *)              echo "[merge $PR] gate=UNREADABLE rc=$gate_rc read='${gate#UNREADABLE }' stderr=$gate_errline (try $gate_try/$GATE_READ_TRIES) — retrying a failed READ; nothing about the repo has been observed yet" >> "$L.log" ;;
                 esac ;;
            esac
            gate_last="$gate"; gate_lastkind="$gate_kind"
          fi ;;
        *)
          # The classifier itself produced nothing (python3 missing/killed). That is a transport
          # failure, and it must never read as `gate=` — say which one it was.
          gate_unread=$(( gate_unread + 1 )); gate_absent=0
          # ⛔ ITS OWN TOKEN (review round 8 P2-1). This arm used to leave `$gate` EMPTY while setting
          # `gate_lastkind=UNREADABLE`, so the terminal line — built from `$gate` — printed `read=''`
          # (an empty datum in the verdict #2596 exists to make legible) AND described the last
          # observation as a failed READ although the read had SUCCEEDED (rc=0, well-formed payload)
          # and it was the CLASSIFIER that died — dropping `pyrc=`, the only datum that names the
          # fault. The token carries both, so the terminal wording (below) can name the classifier.
          gate="CLASSIFIERFAIL pyrc=$gate_pyrc rc=$gate_rc stderr=$gate_errline"
          gate_kind=CLASSIFIERFAIL
          # Same as the read arm: no early break — a window that expires while the classifier cannot
          # run ends in UNAVAILABLE (below), but a classifier that recovers mid-window still wins.
          if [ "$gate_last" != "$gate" ]; then
            echo "[merge $PR] gate=UNREADABLE pyrc=$gate_pyrc rc=$gate_rc read='the classifier produced no verdict' stderr=$gate_errline (try $gate_try) — the watcher itself failed; retrying" >> "$L.log"
            gate_last="$gate"; gate_lastkind=CLASSIFIERFAIL
          fi ;;
      esac
      [ "$gate_try" -lt "$GATE_POLL_TRIES" ] || break
      sleep "$GATE_POLL_SECS"
    done
    # ⛔ THE TERMINAL VERDICT DESCRIBES THE LAST OBSERVATION, NOT THE WORST ONE (review round 7 P2-1).
    # The wait exists because a row can change while it is polled, so a verdict latched at try 1 can be
    # the opposite of what is true at the bound: RED at try 1 then QUEUED (a re-run in flight) at try 3
    # must not say "RED … does not turn green by being polled longer" — that tells the operator not to
    # wait for the exact thing the loop was waiting for — and a read that breaks late must not report a
    # repo STATE (the #2596 misclassification, inverted). `gate_lastkind` is the discriminator: every
    # arm sets it, so it always names the LAST poll's verdict kind.
    if [ -z "$gate_line" ]; then
      case "${gate_lastkind:-}" in
        RED|NOTGREEN)
          if [ "${gate_redkind:-}" = RED ]; then
            gate_verdict=RED; gate_line="gate=${gate_redstate:-<unknown>} (RED, last seen at try ${gate_redtry:-?}/$GATE_POLL_TRIES) — the gate is still not green after the wait; refusing (a red gate does not turn green by being polled longer)"
          else
            gate_verdict=NOTGREEN; gate_line="gate=${gate_redstate:-<unknown>} (NOT GREEN — a NON-RED conclusion that is not evidence of review, last seen at try ${gate_redtry:-?}/$GATE_POLL_TRIES) — refusing after the wait; re-run the check rather than hunting a failure"
          fi ;;
        ABSENT)
          gate_verdict=ABSENT; gate_line="gate=NO-SUCH-CHECK ${gate#ABSENT } (the poll window expired while the surface carried checks and none was named this gate) — want= must match a row in saw= (a reusable-workflow job is reported as '<caller> / <job>', and want= must be the job name)" ;;
        CLASSIFIERFAIL)
          # The read SUCCEEDED; the CLASSIFIER died. Say that, and carry pyrc= — the datum that names it.
          gate_verdict=UNAVAILABLE
          gate_line="gate=UNAVAILABLE ${gate#CLASSIFIERFAIL } (still failing at the end of the $gate_try-poll window) — the check surface was READ but the classifier produced no verdict, so this is a TOOLING failure (python3), not a state of the repo and not transport; nothing about the gate has been observed" ;;
        UNREADABLE|ROWUNREADABLE)
          gate_verdict=UNAVAILABLE
          case "$gate" in
            ROWUNREADABLE*) gate_line="gate=UNAVAILABLE rc=$gate_rc read='${gate#ROWUNREADABLE }' stderr=$gate_errline (still unreadable at the end of the $gate_try-poll window) — the row was FOUND and carries no state, so this is a malformed check surface, not a state of the repo" ;;
            *)              gate_line="gate=UNAVAILABLE rc=$gate_rc read='${gate#UNREADABLE }' stderr=$gate_errline (unreadable on all $gate_unread consecutive poll(s)) — the read never produced a check surface, so this is a TRANSPORT failure, not a state of the repo; the window is unchanged so a transient (gh-core-floor resets_in=…) can clear inside it" ;;
          esac ;;
        ""|EMPTY)
          if [ "${gate_seen_empty:-0}" = 1 ]; then
            gate_line="gate=NOT YET KNOWN want=$REVIEW_GATE last='the check surface was EMPTY' after $gate_try poll(s) / ${gate_wait}s — CI never created a single check row for this head, so the gate was never observable; it needs a completed '$REVIEW_GATE' check in that window"
          else
            gate_line="gate=NOT YET KNOWN want=$REVIEW_GATE last='${gate:-<nothing>}' after $gate_try poll(s) / ${gate_wait}s — the gate was never observed at all in that window"
          fi ;;
        *)
          gate_line="gate=NOT YET KNOWN want=$REVIEW_GATE last='${gate:-<nothing>}' after $gate_try poll(s) / ${gate_wait}s — the gate was still in flight when the wait expired; it needs a completed '$REVIEW_GATE' check, which CI had not produced in that window" ;;
      esac
      [ -n "$gate_verdict" ] || gate_verdict=UNKNOWN
      [ -n "$gate_line" ] || gate_line="gate=NOT YET KNOWN want=$REVIEW_GATE last='${gate:-<nothing>}' after $gate_try poll(s) — unclassified last observation (kind=${gate_lastkind:-none}); this is a gap in the verdict builder, never a pass"
    fi

    # ⛔ EXACTLY ONE terminal `gate=` line per run: every progress line above is a DIFFERENT kind
    # (`NOT YET CREATED` / `PENDING` / `UNREADABLE` / the RED transition), so the terminal verdict is
    # emitted here once and only once.
    echo "[merge $PR] $gate_line" >> "$L.log"
    [ -n "${gate_errf:-}" ] && [ "$gate_errf" != "/dev/null" ] && rm -f "$gate_errf" 2>/dev/null
    # ⛔ NOT parked, deliberately (verified by reading the controller, not assumed): the signed
    # marker IS in the PR body by here (the check above proved it, rather than trusting rc=0), so
    # this head can still merge. A park would make the loop's
    # top-of-cycle parked guard `continue` past a PR whose gate turns green a minute later — a
    # stranded merge, strictly worse than the cost of the retry. A record failure cannot be
    # stranded, which is why THAT is parked.
    if [ "$gate_verdict" != "SUCCESS" ] && [ "$gate_verdict" != "PR_MERGED" ]; then echo "[merge $PR] ABORT: not green — $gate_line (nothing merged, nothing parked)" >> "$L.log"; exit 4; fi
    # ── 4) merge ──
    # ⛔ UNREACHABLE IN RAIL MODE, BY CONSTRUCTION. Rail mode leaves step 3a via rail_attempt,
    # which exits — so a raw `gh pr merge` cannot land a rail repo's PR on its required checks
    # alone (the #1764 bypass). The guard below is the belt to that brace: it turns a future
    # edit that returns from rail_attempt instead of exiting into a loud abort rather than a
    # silent downgrade of the merge authority.
    if [ "${MERGE_VIA:-gate}" = "rail" ]; then
      echo "[merge $PR] ABORT: rail mode reached the raw merge step — the merge authority must not be downgraded to gh pr merge (agent-infra#1825/#1764)" >> "$L.log"
      exit 8
    fi
    if [ "$gate_verdict" != "PR_MERGED" ]; then
      _m1_sp=""
      _m1_self_d="$(python3 -c 'import os,sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"
      for _c in "${O:-}/surface_policy.py" "${_M1_MOD:-}/surface_policy.py" "${_m1_self_d:-}/surface_policy.py"; do
        if [ -n "$_c" ] && [ -f "$_c" ]; then _m1_sp="$_c"; break; fi
      done
      _m1_act_rc=0; _m1_act_out=""
      if [ -z "$_m1_sp" ]; then
        echo "[merge $PR] ABORT: surface_policy.py missing — refusing unguarded direct merge" >> "$L.log"
        exit 4
      fi
      _m1_act_out="$(python3 "$_m1_sp" is-active --repo "$OR" 2>/dev/null)" || _m1_act_rc=$?
      if [ "$_m1_act_rc" -eq 10 ] && [ "$_m1_act_out" = "INACTIVE" ]; then
        :
      elif [ "$_m1_act_rc" -ne 0 ] || [ "$_m1_act_out" != "ACTIVE" ]; then
        echo "[merge $PR] ABORT: surface-policy is-active error (rc=$_m1_act_rc out=${_m1_act_out:-<empty>})" >> "$L.log"
        exit 4
      fi
      if [ "$_m1_act_rc" -eq 0 ] && [ "$_m1_act_out" = "ACTIVE" ]; then
        _m1_base_br="$(gh pr view "$PR" --repo "$OR" --json baseRefName --jq .baseRefName 2>/dev/null)"
        if [ -z "${_m1_base_br:-}" ]; then
          echo "[merge $PR] ABORT: surface-policy could not read baseRefName (fail-closed)" >> "$L.log"
          exit 4
        fi
        _sp_rc=0
        _m1_sv="$(python3 "$_m1_sp" evaluate --require-pass --repo "$OR" --pr "$PR" --head-sha "$HEAD" --expected-base-ref "$_m1_base_br")" || _sp_rc=$?
        if [ "$_sp_rc" -ne 0 ] || [ "${_m1_sv:-}" != "PASS" ]; then
          _da_rc=0
          python3 "$_m1_sp" ensure-auto-disabled --repo "$OR" --pr "$PR" >> "$L.log" 2>&1 || _da_rc=$?
          if [ "$_da_rc" -ne 0 ]; then
            echo "[merge $PR] WARN: ensure-auto-disabled failed (rc=$_da_rc)" >> "$L.log"
          fi
          case "${_m1_sv:-}" in
            PARK_HUMAN_*)
              _m1_pd="$(python3 "$_m1_sp" resolve-park-state-dir 2>/dev/null)" || _m1_pd=""
              if [ -n "$_m1_pd" ]; then
                if ! python3 "$_m1_sp" park-write --state-dir "$_m1_pd" --pr "$PR" --head "$HEAD" \
                     --reason "surface-policy: $_m1_sv (human decision required)" --origin human --preserve-human >> "$L.log" 2>&1; then
                  echo "[merge $PR] WARN: surface-policy park-write failed in $_m1_pd" >> "$L.log"
                fi
              fi ;;
          esac
          echo "[merge $PR] ABORT: surface-policy refused merge (verdict=${_m1_sv:-<error>} rc=$_sp_rc da_rc=$_da_rc)" >> "$L.log"
          exit 4
        fi
        _m1_lb="$(gh pr view "$PR" --repo "$OR" --json baseRefName --jq .baseRefName 2>/dev/null)"
        if [ -z "${_m1_lb:-}" ] || [ "$_m1_lb" != "$_m1_base_br" ]; then
          echo "[merge $PR] ABORT: baseRefName changed before merge ($_m1_base_br -> ${_m1_lb:-<empty>})" >> "$L.log"
          exit 4
        fi
      fi
    fi
    if [ "$gate_verdict" = "PR_MERGED" ]; then
      echo "[merge $PR] MERGED $(date) (already merged externally during gate wait)" >> "$L.log"
      touch "$O/state/merged-$PR.done"
    elif ! closure_proof_for_merge; then
      echo "[merge $PR] REFUSED: closure proof did not validate. See $L.log." >&2
      exit 4
    elif gh pr merge "$PR" --repo "$OR" --squash --match-head-commit "$HEAD" >> "$L.log" 2>&1; then
      echo "[merge $PR] MERGED $(date)" >> "$L.log"
      touch "$O/state/merged-$PR.done"
    else
      # Parity with Step 3's #4749 terminal-state read: if the PR was merged or closed
      # externally while/after gate=SUCCESS, distinguish that from a genuine merge error (#4752).
      _m_pr_rc=0; _m_pr_term=""
      _m_pr_raw="$(gh api "repos/$OR/pulls/$PR" --jq '"\(.state // "")|\(.merged_at // "")|\(.head.sha // "")"' 2>/dev/null)" || _m_pr_rc=$?
      if [ "$_m_pr_rc" -eq 0 ] && [ -n "${_m_pr_raw:-}" ]; then
        case "$_m_pr_raw" in
          *$'\n'*) _m_pr_raw="" ;;
        esac
      fi
      if [ "$_m_pr_rc" -eq 0 ] && [ -n "${_m_pr_raw:-}" ]; then
        case "$_m_pr_raw" in
          *'|'*'|'*'|'*) ;;
          *'|'*'|'*)
            _m_pr_st=""; _m_pr_mt=""; _m_pr_hd=""
            IFS='|' read -r _m_pr_st _m_pr_mt _m_pr_hd <<< "$_m_pr_raw"
            if [ "${_m_pr_st:-}" = "closed" ] && [ -n "${_m_pr_hd:-}" ]; then
              if [ -n "${_m_pr_mt:-}" ]; then
                _m_pr_term=MERGED
              else
                _m_pr_term=CLOSED
              fi
            fi ;;
        esac
      fi
      if [ "$_m_pr_term" = "MERGED" ]; then
        echo "[merge $PR] MERGED $(date) (already merged externally before/during merge command)" >> "$L.log"
        touch "$O/state/merged-$PR.done"
      elif [ "$_m_pr_term" = "CLOSED" ]; then
        echo "[merge $PR] ABORT: PR #$PR closed without merge before/during merge command (nothing merged, nothing parked)" >> "$L.log"
        exit 4
      else
        echo "[merge $PR] merge command failed" >> "$L.log"
      fi
    fi
    ;;
  *)
    # ⛔ TWO DIFFERENT REMEDIES LIVE HERE, and the reviewer's final line is the only thing that
    # separates them (agent-infra#2132). `ISSUES <n>` means findings exist at this head → a FIXER.
    # An EMPTY or unparseable verdict means the reviewer produced NOTHING (cap hit, kill, empty final
    # message) → there is nothing to fix and the only remedy is another REVIEW. The pre-#2132 arm
    # wrote the FIXER marker unconditionally, so every no-verdict run burned a MAX_FIX_TRIES attempt
    # on an unreviewed head and the PR could never converge.
    echo "[merge $PR] NOT CLEAN or no verdict at head=$HEAD (class=$(verdict_class "$LAST"), severity=$(finding_severity "$LAST"))" >> "$L.log"
    # ⛔ THE SEVERITY RIDES THE SAME LINE AS THE CLASS (agent-infra#4241): `ISSUES 2 P3` is a
    # cosmetic finding set (advisory, no fixer) and `ISSUES 2`, `ISSUES 2 P1` and `ISSUES 2 P2` all
    # stay blocking. Nothing else in this arm reads a rank.
    review_state_record "$(verdict_class "$LAST")" "$(finding_severity "$LAST")"
    REV_RECORDED=1   # either a findings marker or a no-verdict record was written above
    ;;
esac
echo "[merge $PR] end $(date)" >> "$L.log"
