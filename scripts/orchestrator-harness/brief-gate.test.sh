#!/usr/bin/env bash
# brief-gate.test.sh — the research-first dispatch gate, DRIVEN, plus a mutation that proves the
# assertions can fail (agent-infra#2258).
#
# WHY THIS SUITE EXISTS IN THIS SHAPE. The gate's whole claim is "a brief with no research contract
# never reaches an agent". Two ways to ship that claim broken: the validator never refuses, or the
# dispatch path never calls it. So the suite has three halves and NONE of them is a grep of the
# validator's own text:
#
#   §A  the validator's decisions, on real brief files (refuse / admit / fail-closed on the edges)
#   §B  the REFUSAL MUST TEACH — the message names every missing element and prints a pasteable block
#   §C  NON-VACUITY — a mutant whose refusal is removed makes §A's two central asserts FAIL. Without
#       this arm, "refused" could be green on a tree where the gate refuses everything (or on a tree
#       where `ck` itself is broken), and nobody would know which.
#   §D  the WIRING, executed: `run_agent` (which covers lane.sh + fix-one.sh + every future caller),
#       `merge-one.sh`'s own run_agent, `nonblocking-dispatch.sh` (foreground), `orch-send.sh`,
#       `safe-send.sh`, and `pr-doctor.py`'s generated brief — each driven with a stub `pi`/`cmux`, so
#       the assertion is "the agent DID NOT RUN", not "the source contains a word".
#   §E  the DECLARED REGISTRY (`brief-gate-census.tsv`): every declared member exists and every
#       declared NEEDLE is still present, so a dispatch path in the registry cannot lose its gate call
#       silently. ⛔ BOUNDED CLAIM: a file added tomorrow that merely MENTIONS the gate reddens nothing
#       here — the membership EQUALITY that used to catch that was a content pin and was deleted
#       (#4336 Part A, PIN row 1). This census is NOT what catches a new launch path: `spawn-gate.test.sh`
#       still pins its `pi -p` invoker sets as equalities and fails a new one BY NAME.
#   §J  the AGREEMENT (#4152): the cheap check (`--check <file>`) and the DISPATCH PATH
#       (`nonblocking-dispatch.sh`) are driven on the SAME brief and compared BY BYTES, so the two
#       callers cannot give one brief two verdicts — and a refusal reports every missing requirement in
#       ONE pass, not one layer per attempt.
#
# Run: bash scripts/orchestrator-harness/brief-gate.test.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Clear Git's repository-local selectors before any fixture Git action (git githooks guidance).
if ! _git_local_env="$(git rev-parse --local-env-vars 2>/dev/null)" || [ -z "$_git_local_env" ]; then
  echo "FATAL: cannot enumerate Git repository selectors" >&2
  exit 2
fi
unset $_git_local_env
unset _git_local_env

# ⛔ THE CAPABILITY GATE IS DISABLED FOR THE ARMS IN THIS FILE, BY NAME AND ON PURPOSE (agent-infra#2935).
# `run_agent` measures the box — one bounded `pi` call — immediately before every launch, and these
# arms drive `run_agent` with a STUB `pi` that never emits the probe's answer token. With the gate live
# here, each arm would spend up to 2 x LANE_PREFLIGHT_BOUND on a stub and then be REFUSED by a gate
# this file is not testing, so an arm about the LOAD or DISK gate would report a capability refusal.
# The capability gate has its own arms (`cell-lane-preflight.test.sh`, and the capability block in
# `spawn-gate.test.sh`, which re-enables it with LANE_PREFLIGHT=1). This is the documented operator
# escape, declared where it applies — not a silent bypass: unsetting it here turns the gate back on and
# these arms go red, which is the assertion that the line is load-bearing rather than decorative.
export LANE_PREFLIGHT=0
# ⛔ AND THE LANE'S OWN `WIP_PATH` IS CLEARED FOR §D, WHICH DRIVES A REAL WORKER (measured 2026-11-07,
# running this suite FROM A FIXER LANE — which is where lanes run it). The worker's exit path roots its
# rescue at `"${WIP_PATH:-$PWD}"` (spawn-gate.sh), so a caller's `WIP_PATH` OUTRANKS the dispatcher's
# `cd "$TMP/wt"`: §D's worker rescued THIS lane's worktree, pushed a `refs/wip/*` ref to the REAL
# origin, and the one arm that watches the worker then missed its 10 s window because the rescue had
# real work to do — a red that was neither the brief gate's nor the branch's. §D is about the BRIEF and
# the delivery section, never about the caller's tree, so the envelope is cleared here the same way the
# capability gate is — declared, not silently `unset` in a helper arms cannot see.
export WIP_PATH=
# ⛔ AND THE MEMORY ARM IS NEUTRALISED FOR THE SAME REASON, one gate over (agent-infra#2387). Every arm
# below drives the SHIPPED `run_agent` with `MAX_LOAD=1000 DISK_MIN_FREE_MB=1` so that a load or disk
# refusal cannot decide an arm about the BRIEF. `run_agent` now also consults available memory before
# load, so on a box under the shipped 2048 MB floor the positive control (`rc=0 started=1`) returned 73
# and the suite reported its own subject — the research-first contract — as broken. `1` disables the
# floor's ability to bind; the SHIPPED default and its arithmetic are asserted in spawn-gate.test.sh,
# which owns them.
export MEM_MIN_AVAIL_MB=1
# ⛔ AND THE DISPATCH TELEMETRY IS OFF FOR THE WHOLE SUITE (agent-infra#4350). The gate writes a
# best-effort event row per `--check` when a CALLER tags it, and this suite drives the shipped
# dispatchers (§D/§J) hundreds of times: without this line every run would append to the LIVE
# `$HOME/orchestrator/state/brief-gate-events.tsv` on whatever box runs it. §L clears it explicitly to
# grade the recorder, and points it at `$TMP` — so the default here is "no writes anywhere", and
# turning it back on is a deliberate act in one block.
export BRIEF_GATE_NO_TELEMETRY=1
# ⛔ Isolate from the host box's keys.env / pi-keys.env (#3672/#5051) so a box configured with
# PI_LANE_PROVIDER=codex does not bypass the stub `pi` in §D's run_agent / nonblocking-dispatch arms.
export ENV_FILE=/dev/null
unset PI_LANE_PROVIDER PI_LANE_MODEL CELL_HOME
ROOT="$(cd "$HERE/../.." && pwd)"
GATE="$HERE/brief-gate.sh"
PASS=0; FAIL=0
ck() { # ck <rc> <message>
  if [ "$1" -eq 0 ]; then printf '  ✅ %s\n' "$2"; PASS=$((PASS+1));
  else printf '  ❌ %s\n' "$2"; FAIL=$((FAIL+1)); fi
}
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[ -s "$GATE" ] && bash -n "$GATE"; ck $? "the validator exists and parses"
[ -x "$GATE" ]; ck $? "the validator is executable (every caller invokes it as a program)"

# ── fixtures ────────────────────────────────────────────────────────────────────────────────────
# One brief per shape. `canonical` is rendered FROM the shipped helper, so the "complete brief" is the
# gate's own advice rather than a hand-typed copy that could drift from it.
CANON="$TMP/canonical.txt"; bash "$GATE" --section lane > "$CANON"
printf 'Just fix the thing. Do not overthink it.\n' > "$TMP/no-research.txt"
sed '/^CONTRADICTION TEST:/d' "$CANON" > "$TMP/no-contradiction.txt"
sed '/^RUNG:/d'              "$CANON" > "$TMP/no-rung.txt"
sed 's/^RUNG:.*/RUNG: 2/'    "$CANON" > "$TMP/rung-no-tool.txt"
sed 's/^RUNG:.*/RUNG: web_search model="sonar"/' "$CANON" > "$TMP/rung-no-digit.txt"
: > "$TMP/empty.txt"

echo
echo "§A the validator's decisions on real brief files"
bash "$GATE" --check "$TMP/no-research.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(i) a brief with NO research section is REFUSED with 80 (got $rc)"
bash "$GATE" --check "$TMP/no-contradiction.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(ii) research present but NO contradiction test is REFUSED with 80 (got $rc)"
bash "$GATE" --check "$TMP/no-rung.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(ii-b) research + contradiction but NO RUNG/tool line is REFUSED with 80 (got $rc)"
bash "$GATE" --check "$TMP/rung-no-tool.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(ii-c) a RUNG with no tool named is REFUSED (a digit alone is not a decision) (got $rc)"
# ⛔ `(ii-d)` WAS FLIPPED, NOT DELETED (#4350, AX #10183 Rule 1). It used to assert that
# `RUNG: web_search model="sonar"` is REFUSED for omitting the redundant digit — but `web_search` with
# the model named IS rung 2, unambiguously, so the refusal was about spelling and cost four measured
# dispatch round trips (#4350 attempts 1-3). The BEHAVIOUR it was defending — "the rung is a decision,
# not a decoration" — is still asserted, by `(ii-c)` (a bare digit with no tool is refused) and by the
# refusal of `exa`-only / `not taken` / bare-digit lines in §L2. What is asserted HERE is that the
# healed line is ADMITTED and that the healing is ECHOED, never silent: a normalisation the author
# cannot see is a second way to be surprised.
out="$(bash "$GATE" --check "$TMP/rung-no-digit.txt" lane 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(ii-d) a tool-only RUNG line is NORMALISED, not refused — web_search with the model named IS rung 2 (got $rc)"
grep -q 'brief-gate: normalised RUNG' <<<"$out"; ck $? "(ii-d-b) …and the healing is ECHOED on stderr (AX #10183 §1: supplied meaning is never silent)"
bash "$GATE" --check "$CANON" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(iii) a COMPLETE brief PASSES with 0 (got $rc)"
for role in lane fixer reviewer worker; do
  bash "$GATE" --section "$role" > "$TMP/section-$role.txt" 2>/dev/null
  bash "$GATE" --check "$TMP/section-$role.txt" "$role" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ]; ck $? "the canonical section for role '$role' satisfies the validator (the gate cannot refuse its own advice) (got $rc)"
done
# Fail-closed edges. Each one is a state a caller really reaches: a caller that forgot the file, a
# pipeline that produced nothing, and a role typo in a wrapper.
bash "$GATE" --check "$TMP/empty.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "an EMPTY brief is refused, not read as 'nothing to check' (got $rc)"
bash "$GATE" --check "$TMP/does-not-exist.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "a MISSING brief file is refused (got $rc)"
bash "$GATE" --check "$CANON" banana >/dev/null 2>&1; rc=$?
[ "$rc" -eq 78 ]; ck $? "an UNKNOWN role is 78 (cannot verify), never a pass (got $rc)"
bash "$GATE" --no-such-flag >/dev/null 2>&1; rc=$?
[ "$rc" -eq 78 ]; ck $? "bad usage is 78, not 0 (got $rc)"
bash "$GATE" --check - lane < "$CANON" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "a brief on STDIN is admitted (pane orders are passed inline, not as files) (got $rc)"
# Scope: a label AFTER the section's closing heading is outside the contract. A validator that just
# grepped the whole file for `EXTERNAL:` would admit a brief whose section is an empty stub with the
# real content pasted somewhere else — the shape a hurried author produces.
{ printf '## RESEARCH FIRST\nINTERNAL: only this line is inside the section\n\n## Notes\n'
  printf 'EXTERNAL: pasted below the section\nRUNG: 2 — web_search model="sonar"\nCONTRADICTION TEST: none\n'; } > "$TMP/scoped.txt"
bash "$GATE" --missing "$TMP/scoped.txt" 2>/dev/null | grep -qx 'EXTERNAL'; ck $? "a label OUTSIDE the research section does not count (scoping is enforced)"
# Bold / bullet / numbered / subsection spellings must all be accepted: the contract is about the
# content, not about markdown style, and refusing a well-formed brief teaches authors to fight the gate.
# ⛔ THE PREVIOUS WORK BLOCK IS INCLUDED HERE FOR THE REASON IT EXISTS (#3484): this fixture's subject is
# MARKDOWN SPELLINGS, so it must satisfy the OTHER contracts completely — otherwise a refusal reported
# here would be about the absent PW block and this arm would prove nothing about style.
{ printf '## RESEARCH FIRST\n### Internal\n- **INTERNAL:** read the tracker first\n### External\n1. EXTERNAL: fetch the RFC\n'
  printf 'RUNG: 3 — web_fetch https://example.com/rfc\nCONTRADICTION TEST: no recorded decision reaches this work\n'
  printf '\n## PREVIOUS WORK\n- **CLAIM:** unclaimed\n- **WIP:** issue-<N> -> none (measured in fixture)\n'
  # ⛔ `printf` NEEDS A FORMAT STRING: a line starting with `-` is parsed as an OPTION and the whole
  # argument is dropped (`printf: - : invalid option`), which silently produced a fixture that was
  # short three labels — a vacuous-arm generator, not a spelling test.
  printf '%s\n' '- **BRANCH:** none' '- **WORKTREE:** none' '- **PRIOR:** no previous attempt'; } > "$TMP/styled.txt"
bash "$GATE" --check "$TMP/styled.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "bold/bullet/numbered/subsection spellings are all admitted (got $rc)"

echo
# ── §A2 THE REVIEW ROUND (#3441) — the mandate PAST ROUND 3, and the round as a real input ──────
# Owner ruling (2026-11-04): from round 4 a REVIEW brief must name what COMPARABLE / COMPETITOR
# implementations do, because rounds 1-3 converge on "is this line correct" (a local read CAN answer)
# and past round 3 the loop has stopped converging. Before this change the brief generator had NO
# round input at all, so round 1 and round 7 were briefed identically and the mandate could not be
# expressed — let alone enforced.
echo "§A2 the review ROUND — the mandate past round 3, and the round as a real input (agent-infra#3441)"
# ⛔ THE REQUIREMENT IS A LABEL (`COMPARABLES:`), NOT A WORD-SEARCH INSIDE `EXTERNAL:` — and that is a
# fix a fresh review of this very change forced. The first draft matched /comparable|competitor/ in the
# EXTERNAL line, and the canonical block THIS GATE EMITS says "how comparable systems solve this", so
# the clause was satisfied by the gate own boilerplate for every generated brief at every round: a gate
# whose PASS was supplied by itself, inert on the one path #3441 exists for. The fixtures below pin
# both directions — a brief with the full research contract but NO `COMPARABLES:` line is admitted at
# rounds 1-3 and refused from 4 — and the strongest arm is (r7-canon3): a brief built by the ROUND-3
# generator is REFUSED when it is used at round 7, which is the missing-round-plumbing defect itself.
# ⛔ EVERY FIXTURE BELOW ALSO CARRIES THE #3442 NON-VACUITY BLOCK, AND THAT IS PART OF THE MERGE, NOT
# DECORATION. `main` added a THIRD reviewer requirement while this branch was open (a `MUTATION
# ATTRIBUTION` section — #3442/#3481), so a reviewer brief that carries only the research contract is
# now refused for a reason that has nothing to do with the round. Without the block these arms redden
# with rc=80 at ROUND 1 as well, i.e. they would measure #3442 instead of the round they name — the
# same "the arm cannot tell which contract failed" defect §A pins for the missing tokens. The block
# is identical across the fixtures ON PURPOSE: the only variable any of these arms may move is the
# `COMPARABLES:` line and the round.
# ⛔ THE SAME MERGE-TIME REASON APPLIES AGAIN TO #3484's `PREVIOUS WORK` BLOCK, which landed while
# this branch was open: the contract is UNIVERSAL (every role, every round), so a round fixture
# without it is refused at round 1 as well and the arm would measure #3484 instead of the round it
# names. `PW_FIXTURE` is appended to every round fixture below, identically, for that reason — the
# arms must move ONE variable.
PW_FIXTURE='## PREVIOUS WORK
CLAIM: unclaimed (fixture)
WIP: issue-9999 -> none (measured in the round fixture)
BRANCH: none
WORKTREE: none
PRIOR: no previous attempt'
printf '## RESEARCH FIRST\nINTERNAL: read the diff at the head.\nEXTERNAL: vendor docs for the review gate only.\nRUNG: 2 — web_search model="sonar"\nCONTRADICTION TEST: no recorded decision reaches this work.\n\n## MUTATION ATTRIBUTION\nNO NEW ASSERTIONS: round fixture — this brief carries no assertion of its own.\n\n%s\n' "$PW_FIXTURE" > "$TMP/rev-vendor.txt"
printf '## RESEARCH FIRST\nINTERNAL: read the diff at the head.\nEXTERNAL: vendor docs for the review gate only.\nCOMPARABLES: comparable harnesses (an agent CI gate) cap review rounds and escalate at the ceiling.\nRUNG: 2 — web_search model="sonar"\nCONTRADICTION TEST: no recorded decision reaches this work.\n\n## MUTATION ATTRIBUTION\nNO NEW ASSERTIONS: round fixture — this brief carries no assertion of its own.\n\n%s\n' "$PW_FIXTURE" > "$TMP/rev-cmp.txt"
for r in 1 2 3; do
  bash "$GATE" --check "$TMP/rev-vendor.txt" reviewer "$r" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ]; ck $? "(r$r) a brief with NO comparables line is ADMITTED at round $r — the mandate starts at 4 (got $rc)"
done
for r in 4 7 12; do
  bash "$GATE" --check "$TMP/rev-vendor.txt" reviewer "$r" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 80 ]; ck $? "(r$r) the same brief is REFUSED with 80 at round $r (got $rc)"
done
bash "$GATE" --check "$TMP/rev-cmp.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "a round-7 brief that DOES carry comparables is admitted (got $rc)"
# The refusal is ATTRIBUTABLE: the round clause has its own token, so a message that omitted it could
# not pass as "the author already knows about comparables".
bash "$GATE" --missing "$TMP/rev-vendor.txt" reviewer 7 2>/dev/null | grep -qx 'EXTERNAL-COMPARABLES'; ck $? "the missing token is EXTERNAL-COMPARABLES — one element, not a generic refusal"
OUTR="$(bash "$GATE" --check "$TMP/rev-vendor.txt" reviewer 7 2>&1)"
grep -q 'COMPARABLE / COMPETITOR' <<<"$OUTR"; ck $? "the round-4 refusal TEACHES what is missing (a comparables line)"
grep -q 'round: 7' <<<"$OUTR"; ck $? "…and names the round it was refused at, so the author can see the input took effect"
# THE ROUND REACHES THE GENERATED BLOCK, which is the half a validator alone cannot give: every
# briefing caller splices `--section`, so a mandate that only lived in the validator would be advice.
bash "$GATE" --section reviewer 7 > "$TMP/sec-r7.txt" 2>/dev/null
grep -q '^COMPARABLES:' "$TMP/sec-r7.txt"; ck $? "--section reviewer 7 emits a COMPARABLES: line (the round is an INPUT to the canonical text)"
bash "$GATE" --section reviewer 3 > "$TMP/sec-r3.txt" 2>/dev/null
grep -q '^COMPARABLES:' "$TMP/sec-r3.txt"; rc=$?
[ "$rc" -ne 0 ]; ck $? "--section reviewer 3 does NOT (round 3 was never the problem to solve)"
bash "$GATE" --check "$TMP/sec-r7.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "the round-7 canonical block SATISFIES the round-7 validator (the gate cannot refuse its own advice) (got $rc)"
# ⛔ STATED RESIDUAL, PINNED AS BEHAVIOUR (fresh review of #3441, P2): THIS IS A *DELIVERY* CHECK, NOT A
# DEPTH CHECK. A brief whose `COMPARABLES:` line is nothing but the mandate's OWN wording names no
# comparable at all, and it is ADMITTED — because the gate reads the BRIEF, and the answer to "what do
# comparables do" lives in the reviewer's VERDICT. The alternative was worse: rejecting the placeholder
# would refuse `merge-one.sh`'s own generated brief (it splices exactly this block) at exit 80, i.e. it
# would break every round-≥4 review in order to make a text check look stronger than it is. So the
# clause guarantees the mandate REACHES the reviewer and refuses a hand-authored brief that dropped the
# label; it cannot guarantee the reviewer complied. Pinned here so the stronger reading — the one the
# README used to carry — cannot be re-adopted by a later lane without reddening this arm.
{ printf '## RESEARCH FIRST\nINTERNAL: read the head.\nEXTERNAL: vendor docs only.\nRUNG: 3 — web_fetch https://x\n'
  printf 'COMPARABLES: name at least one COMPARABLE / COMPETITOR implementation and say how it solves it.\n'
  printf 'CONTRADICTION TEST: none recorded.\n'
  printf '\n## MUTATION ATTRIBUTION\nNO NEW ASSERTIONS: round fixture — this brief carries no assertion of its own.\n\n%s\n' "$PW_FIXTURE"; } > "$TMP/cmp-boilerplate.txt"
bash "$GATE" --check "$TMP/cmp-boilerplate.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(residual) the mandate's own wording SATISFIES the clause — a DELIVERY check, not a depth check (got $rc)"
# …and the delivery half is real and non-vacuous: the SAME brief with the label DELETED is refused. Without
# this contrast the arm above would pin the clause as unfalsifiable rather than as a weakened one.
grep -v '^COMPARABLES:' "$TMP/cmp-boilerplate.txt" > "$TMP/cmp-boilerplate-no.txt"
bash "$GATE" --check "$TMP/cmp-boilerplate-no.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(residual) …but the SAME brief with the label DELETED is REFUSED — the clause is non-vacuous on delivery (got $rc)"
# (r7-canon3) ⛔ THE ARM THAT WOULD HAVE CAUGHT THE VACUOUS GATE: a brief generated at the WRONG round
# is refused by the round it is used at. This is the plumbing defect #3441 names, pinned as behaviour.
bash "$GATE" --check "$TMP/sec-r3.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(r7-canon3) a ROUND-3 generated brief is REFUSED when used at round 7 — the round really is an input (got $rc)"
# ⛔ THE LABEL IS SCOPED TO THE RESEARCH SECTION, LIKE ITS SIBLINGS (round 2 review, P2). `cmp` was set
# outside the `ins` guard, so a `COMPARABLES:` line under an unrelated heading satisfied the round>=4
# clause — the same trick §A refuses for `EXTERNAL:` ("scoping is enforced"). Pinned in both directions.
{ printf '## RESEARCH FIRST\nINTERNAL: read the head.\nEXTERNAL: vendor docs only.\nRUNG: 3 — web_fetch https://x\n'
  printf 'CONTRADICTION TEST: none recorded.\n\n## NOTES\nCOMPARABLES: out of the research section\n'
  printf '\n## MUTATION ATTRIBUTION\nNO NEW ASSERTIONS: round fixture — this brief carries no assertion of its own.\n\n%s\n' "$PW_FIXTURE"; } > "$TMP/cmp-outside.txt"
bash "$GATE" --check "$TMP/cmp-outside.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "a COMPARABLES line OUTSIDE the research section does NOT satisfy round 4+ (got $rc)"
bash "$GATE" --check "$TMP/cmp-outside.txt" reviewer 3 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "…and the same brief is still admitted at round 3, where the clause does not apply (got $rc)"
# STATED RESIDUAL, pinned as behaviour so nobody discovers it as a surprise: a caller that passes NO
# round gets the round-3 contract. `merge-one.sh` always supplies one (`REV_ROUND`, else
# `state/reviewround-<PR>`), so our own path cannot reach this — a HAND-authored brief can.
bash "$GATE" --check "$TMP/rev-vendor.txt" reviewer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(residual) NO round supplied => the round-3 contract applies (a lost round cannot buy the mandate) (got $rc)"
bash "$GATE" --check "$TMP/rev-vendor.txt" reviewer banana >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(residual) a GARBAGE round is treated as unknown, not as a high one (got $rc)"
# ⛔ FAIL-OPEN ARITHMETIC ON THE ROUND (fresh review, P2): `$(( 10#… ))` on a longer-than-nine-digit
# value WRAPS NEGATIVE, and a negative round is neither 0 nor >= the threshold — it would slip past the
# mandate entirely. Pinned so the bound cannot be dropped.
bash "$GATE" --check "$TMP/rev-vendor.txt" reviewer 9223372036854775808 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(round-bound) an absurd-but-numeric round is coerced to UNKNOWN (0), never wrapped negative past the mandate (got $rc)"
bash "$GATE" --check "$TMP/rev-cmp.txt" reviewer 9223372036854775808 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "…and the wrapped value does not REFUSE a brief either (the coercion is to 0, not to a huge round) (got $rc)"
# ── NON-VACUITY, TWO MUTANTS because the arm makes TWO claims (#3441 acceptance: "mutation-test that
# refusal"). Both are derived FROM THE SHIPPED FILE so they track it, and both assert the file CHANGED
# — a sed whose anchor stopped matching yields an unchanged file and would prove nothing.
MUT2="$TMP/mutant-nocmp.sh"
sed 's/^  if (gr_role == "reviewer".*EXTERNAL-COMPARABLES"$/  # MUTANT: the round-4 refusal is removed/' "$GATE" > "$MUT2"
diff -q "$GATE" "$MUT2" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "MUTANT-A really changed the file (the sed anchor still matches the awk refusal)"
bash -n "$MUT2" && bash "$MUT2" --section reviewer 7 >/dev/null 2>&1; ck $? "MUTANT-A still parses and renders (a program, not a syntax error failing for the wrong reason)"
bash "$MUT2" --check "$TMP/rev-vendor.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "MUTATION-A: 'a round-7 brief with no comparables is refused' now FAILS — the mutant admits it (rc=$rc, §A2 would report ❌)"
bash "$MUT2" --check "$TMP/rev-vendor.txt" reviewer 3 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "MUTATION-A leaves the round-3 arm UNCHANGED — the refusal is scoped to the round, not blanket (rc=$rc)"
MUT3="$TMP/mutant-nosection.sh"
# MUTANT-B removes the round>=4 EMISSION from the generator — the plumbing half. It must redden
# (r7-canon3)'s sibling: the round-7 canonical block would no longer satisfy the round-7 validator.
# ⛔ MUTATE THE CONDITION, NOT THE STRING: `round_note` is a multi-line assignment, so replacing its
# first line alone yields a file that does not parse — a mutant that fails for the wrong reason.
sed 's/\[ "\$rnd" -ge "\$BRIEF_GATE_COMPARABLE_ROUND" \]/[ "$rnd" -ge 999 ]/' "$GATE" > "$MUT3"
diff -q "$GATE" "$MUT3" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "MUTANT-B really removed the round>=4 emission (the sed anchor still matches)"
bash -n "$MUT3" && bash "$MUT3" --section reviewer 7 > "$TMP/sec-m3.txt" 2>/dev/null; ck $? "MUTANT-B still parses and renders a section"
bash "$MUT3" --check "$TMP/sec-m3.txt" reviewer 7 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "MUTATION-B: without the emission the round-7 canonical block is REFUSED by the round-7 validator — 'the gate cannot refuse its own advice' would report ❌ (rc=$rc)"

echo
echo "§B the refusal TEACHES — it names what is missing and prints a pasteable block"
OUT="$(bash "$GATE" --check "$TMP/no-research.txt" lane 2>&1)"
grep -q 'RESEARCH FIRST' <<<"$OUT"; ck $? "the refusal names the missing RESEARCH FIRST section"
grep -q 'CONTRADICTION TEST' <<<"$OUT"; ck $? "…and the missing CONTRADICTION TEST line"
grep -q 'INTERNAL:' <<<"$OUT"; ck $? "…and the INTERNAL field it wants"
grep -q 'RUNG:' <<<"$OUT"; ck $? "…and the RUNG field it wants"
grep -qF 'brief-gate.sh --section lane' <<<"$OUT"; ck $? "…and names the command that prints the canonical block (the remedy, not just the fault)"
grep -q '^\[brief-gate\]   ## RESEARCH FIRST' <<<"$OUT"; ck $? "…and PRINTS the canonical block, indented, ready to paste"
grep -q '2258' <<<"$OUT"; ck $? "…and cites the record (agent-infra#2258) so the author can read why"
grep -qi 'NOTHING WAS STARTED' <<<"$OUT"; ck $? "…and states that nothing was consumed (the author is not debugging a phantom dispatch)"
# The refusal for ONE missing element must not claim the others are missing too: a message that
# always lists everything is a message nobody reads past.
OUT1="$(bash "$GATE" --check "$TMP/no-contradiction.txt" lane 2>&1)"
{ grep -q 'CONTRADICTION TEST' <<<"$OUT1" && ! grep -q '`INTERNAL:`' <<<"$OUT1"; }; ck $? "a brief missing ONLY the contradiction test is told only that (the message is not a fixed blob)"

echo
echo "§C NON-VACUITY — the mutation makes §A's two central asserts FAIL"
# ⛔ MUTATE THE VALIDATOR, NOT THE TEST. The mutant is derived FROM THE SHIPPED FILE (so it tracks it)
# by deleting the refusal: `brief_gate_missing` is redefined to print nothing, which is exactly the
# "always pass" defect. If §A would stay green under that mutation, §A is testing nothing.
MUT="$TMP/mutant.sh"
# The mutation is on the DECISION line, not the function header: replacing the header alone leaves the
# body behind and yields a syntax error, i.e. a mutant that fails for the wrong reason.
# ⛔ THE ANCHOR IS THE DECISION ITSELF, IN ITS CURRENT SHAPE (#3484 moved it from a one-line `||` to an
# `if`/`then` because the PREVIOUS WORK cross-check had to run on the SAME body — a `||` short-circuit
# would have returned before it). The `sed` still targets ONE line and the arm below asserts the file
# really changed, so a future refactor that moves it again reddens here instead of silently weakening §C.
sed 's/^  if \[ -z "\$miss" \]; then$/  if true; then  # MUTANT: always pass/' "$GATE" > "$MUT"
# The transformation is ASSERTED, not assumed: if the anchor stops matching, sed yields an UNCHANGED
# file and the arms below would "pass" for the wrong reason.
diff -q "$GATE" "$MUT" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "the mutation REALLY changed the file (the sed anchor still matches)"
bash -n "$MUT"; ck $? "the mutant still parses — it is a program, not a syntax error that fails for the wrong reason"
bash "$MUT" --section lane >/dev/null 2>&1; ck $? "the mutant is ALIVE (it still renders the section) — the mutation removed the refusal only"
bash "$MUT" --check "$TMP/no-research.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "MUTATION: (i) 'no research section is refused' now FAILS — the mutant admits it (rc=$rc, §A would report rc=$rc as ❌)"
bash "$MUT" --check "$TMP/no-contradiction.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "MUTATION: (ii) 'no contradiction test is refused' now FAILS — the mutant admits it (rc=$rc, §A would report rc=$rc as ❌)"
# …and the OTHER direction: a validator that refuses everything is equally useless, so pin that a
# complete brief is ADMITTED by the shipped gate (already §A.iii) and that the mutation is not the
# only way to be wrong.
# ⛔ THE REFUSE-EVERYTHING MUTANT FLIPS THE CONDITION, IT DOES NOT SEED `miss` (#3484). Seeding `miss`
# before an `if true;` takes the EARLY-RETURN branch and returns 0 — the opposite of what this arm
# intends — so the arm would go green for the wrong reason. `if false;` skips the return and falls
# through to the refusal text with whatever `miss` holds, EMPTY included.
sed 's/^  if \[ -z "\$miss" \]; then$/  if false; then  # MUTANT: always refuse/' "$GATE" > "$TMP/mutant-refuse.sh"
bash "$TMP/mutant-refuse.sh" --check "$CANON" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "MUTATION (other direction): 'a complete brief passes' FAILS when the gate refuses everything (rc=$rc)"

echo
echo "§F the NON-VACUITY contract (#3442) — the reviewer brief must carry a mutation attribution"
# ── WHAT THIS SECTION PINS. A clean REVIEW was the one claim in the system nobody had to prove could
# fail, so five PRs in one night were reviewed clean over assertions that stay GREEN with the bug
# restored (docs/ops/review-non-vacuity-baseline.md). The gate now demands the block from the REVIEWER
# role, and `record-review.sh` calls the SAME parser on a review artifact, so these arms are the shape
# half of that contract. §G is the mutation proof that they can FAIL.
REV_CANON="$TMP/canonical-reviewer.txt"; bash "$GATE" --section reviewer > "$REV_CANON"
# The block is the LAST section of the canonical reviewer brief, so dropping from its heading to EOF
# yields a brief that is complete in every OTHER respect — the fixture that isolates this requirement.
sed '/^## MUTATION ATTRIBUTION/,$d' "$REV_CANON" > "$TMP/reviewer-no-mutation.txt"
grep -q '^CONTRADICTION TEST:' "$TMP/reviewer-no-mutation.txt"; ck $? "fixture: the reviewer brief WITHOUT the block is otherwise complete (research + contradiction test intact)"
bash "$GATE" --check "$TMP/reviewer-no-mutation.txt" reviewer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(i) a REVIEWER brief with NO mutation attribution is REFUSED with 80 (got $rc)"
bash "$GATE" --missing "$TMP/reviewer-no-mutation.txt" reviewer 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "…and the missing token NAMES the block (MUTATION-ATTRIBUTION)"
# ⛔ THE OTHER DIRECTION, and it is what keeps this from being a wall on every dispatch: the identical
# brief is a VALID brief for a non-reviewer role, so the requirement is scoped to the role that makes
# the claim — not to the file.
bash "$GATE" --check "$TMP/reviewer-no-mutation.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(ii) the SAME brief is still admitted for role 'lane' — the requirement belongs to the role, not the file (got $rc)"
bash "$GATE" --check "$REV_CANON" reviewer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(iii) the canonical reviewer brief PASSES (the gate cannot refuse its own advice) (got $rc)"
# …and the one-line disclosure a reviewer's lane log carries names it too, or an operator grepping the
# log sees the research contract and would not know the verdict half exists.
bash "$GATE" --line reviewer | grep -q '3442'; ck $? "(iv) the reviewer one-line disclosure names the non-vacuity contract"
bash "$GATE" --line lane | grep -q '3442'; rc=$?
[ "$rc" -ne 0 ]; ck $? "(iv-b) …and the LANE line does not (the block is not demanded of a lane brief)"
# ── the parser, on the four shapes the artifact side can actually be in.
printf '## MUTATION ATTRIBUTION\n\nI read the diff and it looks right.\n' > "$TMP/mut-prose.txt"
bash "$GATE" --mutation-missing "$TMP/mut-prose.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(v) a heading with prose and no table is REFUSED (a heading alone is not an attribution)"
printf '## MUTATION ATTRIBUTION\n\n| assertion | note | reddened row |\n|---|---|---|\n| a | b | c |\n' > "$TMP/mut-nocol.txt"
bash "$GATE" --mutation-missing "$TMP/mut-nocol.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(vi) a table whose header never names the MUTANT is REFUSED (the attribution key is the column, not the prose)"
# ⛔ EACH OF THE THREE COLUMN KEYS GETS ITS OWN FIXTURE (review cycle 4, P1 — VACUOUS ARM). This one
# used to omit BOTH `mutant` and `redden`, so deleting EITHER term of the header test was masked by
# the other: §G's §F(vi) mutant could not say which key it had removed. Each fixture below lacks
# EXACTLY ONE key and carries a real data row, so under the mutant that stops requiring that key the
# table is a COMPLETE attribution — and the arm goes RED, which is the only thing that makes it a test.
printf '## MUTATION ATTRIBUTION\n\n| assertion | mutant | what I checked |\n|---|---|---|\n| a | b | c |\n' > "$TMP/mut-noredden.txt"
bash "$GATE" --mutation-missing "$TMP/mut-noredden.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(vi-b) …and a table that never names the REDDENED ROW is REFUSED"
printf '## MUTATION ATTRIBUTION\n\n| note | mutant | reddened row |\n|---|---|---|\n| a | b | c |\n' > "$TMP/mut-noassertion.txt"
bash "$GATE" --mutation-missing "$TMP/mut-noassertion.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(vi-c) …and a table that never names the ASSERTION is REFUSED"
printf '## MUTATION ATTRIBUTION\n\n| assertion | mutant | reddened row |\n|---|---|---|\n' > "$TMP/mut-norow.txt"
bash "$GATE" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "(vii) a header with EVERY data row deleted is REFUSED (a header is not a kill)"
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: docs-only — the diff touches docs/ops/*.md and adds no assertion.\n' > "$TMP/mut-none.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-none.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(viii) the NO NEW ASSERTIONS exemption is REACHABLE — a diff that adds no assertion is not deadlocked (got '$miss')"
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS:\n' > "$TMP/mut-none-empty.txt"
bash "$GATE" --mutation-missing "$TMP/mut-none-empty.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(viii-b) …but a BARE 'NO NEW ASSERTIONS:' with no reason is REFUSED (an unexplained exemption is how the block becomes a rubber stamp)"
# ⛔ THE CARRIER THE RECORD PATH ACTUALLY USES: a GitHub comment body arrives @tsv-ESCAPED, so its
# newlines are the two characters `\n` and the whole artifact is ONE awk record. A line-oriented
# parser finds no heading there and would refuse EVERY honest review — the `13v1` arm in
# record-review.test.sh proves the same thing end-to-end; this pins the parser half where it lives.
printf '%s' '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: docs-only — the diff adds no assertion.\n' > "$TMP/mut-tsv.txt"
[ "$(grep -c '' "$TMP/mut-tsv.txt")" = "1" ]; ck $? "fixture: the escaped carrier really is ONE line (otherwise this arm proves nothing about @tsv)"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-tsv.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(ix) a ONE-LINE @tsv-escaped body is parsed (the review-artifact carrier; got '$miss')"
bash "$GATE" --mutation-missing "$TMP/does-not-exist-mut.txt" 2>/dev/null | grep -qx 'NO-FILE'; ck $? "(x) an UNREADABLE artifact is refused as NO-FILE, never admitted (fail-closed)"
# ── THE SHAPED-BUT-VACUOUS CARRIERS (fresh-context review of #3442, P1/P2). Each of these carries the
#    SHAPE of an attribution and NONE of its content — which is the exact vacuity the contract exists to
#    refuse, so each is a separate arm rather than a variant of (v)–(vii).
printf '## MUTATION ATTRIBUTION\n\n| assertion (file:line) | mutant | reddened row | observed |\n|---|---|---|---|\n' > "$TMP/mut-hdr-decorated.txt"
bash "$GATE" --mutation-missing "$TMP/mut-hdr-decorated.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "(xi) a header whose FIRST CELL is DECORATED ('assertion (file:line)') with no data rows is REFUSED — the header is excluded by POSITION, not by matching its text"
printf '## MUTATION ATTRIBUTION\r\n\r\n| assertion | mutant | reddened row | observed |\r\n|---|---|---|---|\r\n' > "$TMP/mut-crlf.txt"
bash "$GATE" --mutation-missing "$TMP/mut-crlf.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "(xii) …and that header-plus-rule table delivered over CRLF is REFUSED too (the trailing \\r made the RULE the data row)"
printf '## Review\n\nQuoting the shape:\n\n```\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened row | observed |\n|---|---|---|---|\n| example | example | example | ok |\n```\n' > "$TMP/mut-fenced.txt"
bash "$GATE" --mutation-missing "$TMP/mut-fenced.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xiii) a block inside a TRIPLE-BACKTICK fence is QUOTED, not claimed — the artifact still carries no attribution"
printf '## MUTATION ATTRIBUTION\n\n| assertion (file:line) | mutant | reddened row | observed |\n|---|---|---|---|\n| a:1 | sed s/x/y/ | §A | ❌ rc=1 |\n' > "$TMP/mut-hdr-decorated-full.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xiv) POSITIVE CONTROL: a decorated header WITH a real data row is ADMITTED — the position rule excludes the header, never the table (got '$miss')"
# ── CYCLE 2: THE CARRIER THE RECORDER ACTUALLY FEEDS, AND THE TWO DIRECTIONS OF OVER-BLOCK. The
#    escape reversal runs here because `evidence_fetch` hands this program a `jq @tsv` body; a fix that
#    only handles a REAL CR/LF file fixes the fixture, not the path that mints records.
printf '## MUTATION ATTRIBUTION\\r\\n\\r\\n| assertion | mutant | reddened row | observed |\\r\\n|---|---|---|---|\\r\\n' > "$TMP/mut-tsv-crlf.txt"
[ "$(grep -c '' "$TMP/mut-tsv-crlf.txt")" = "1" ]; ck $? "fixture: the CRLF+@tsv carrier is ONE line of literal \\r\\n escapes (the shape jq @tsv emits)"
bash "$GATE" --mutation-missing "$TMP/mut-tsv-crlf.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "(xv) the SAME header-plus-rule table through the @tsv carrier is REFUSED (an escaped \\r left unreversed made the RULE the data row)"
printf '## MUTATION ATTRIBUTION\n\n| assertion | mutant | reddened row |\n|---|---|---|\n| a:1 | sed s/a\\nb// | §A |\n' > "$TMP/mut-literal-escape.txt"
grep -q 's/a\\nb//' "$TMP/mut-literal-escape.txt"; ck $? "fixture: a real multi-line artifact whose CELL contains a literal backslash-n (a newline-editing mutant)"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-literal-escape.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xvi) …is ADMITTED — un-escaping a REAL multi-line body splits that cell and REFUSES an honest row (got '$miss')"
printf '## Review\n\n~~~text\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened row | observed |\n|---|---|---|---|\n| example | example | example | ok |\n~~~\n' > "$TMP/mut-tilde.txt"
bash "$GATE" --mutation-missing "$TMP/mut-tilde.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xvii) a QUOTE inside a tilde fence is quoted too — CommonMark has two fence characters, and the paste-back shape is the same"
printf '## MUTATION ATTRIBUTION\n\n    | assertion | mutant | reddened row | observed |\n    |---|---|---|---|\n    | example | example | example | ok |\n' > "$TMP/mut-indented.txt"
bash "$GATE" --mutation-missing "$TMP/mut-indented.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(xviii) …and a 4-SPACE INDENTED table under a real heading is an indented CODE BLOCK, not a data row — REFUSED, and the token names the COLUMN it therefore never supplied (a two-token match could not tell which guard fired)"
printf '  ## MUTATION ATTRIBUTION\n\n| assertion | mutant | reddened row | observed |\n|---|---|---|---|\n| a | b | c | d |\n' > "$TMP/mut-indented-heading.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-indented-heading.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xix) a heading indented by 1–3 spaces is a HEADING (Markdown) and its table is ADMITTED — requiring column 0 would deadlock an honest verdict until it is reflowed (got '$miss')"
# ── CYCLE 3: THE SUMMARY TABLE ABOVE THE ATTRIBUTION, AND GFM'S OPTIONAL OUTER PIPES.
#    A "what I ran" table is the NORMAL shape of a review comment, and it sits ABOVE the attribution
#    table — so a row seen before the header must not survive into it.
printf '## MUTATION ATTRIBUTION\n\nWhat I ran:\n\n| suite | result | notes |\n|---|---|---|\n| brief-gate.test.sh | 183 pass, 1 known-fail | pre-existing |\n\nNow the attribution:\n\n| assertion | mutant (the edit that reverts the fix) | reddened row | observed |\n|---|---|---|---|\n' > "$TMP/mut-table-before-header.txt"
bash "$GATE" --mutation-missing "$TMP/mut-table-before-header.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "(xx) a SUMMARY table above the attribution does not donate a row to it — the attribution header with no rows of its own is REFUSED"
printf '## MUTATION ATTRIBUTION\n\nassertion | mutant | reddened row | observed\n---|---|---|---\n| x.sh:1 | sed s/a/b/ | §A | rc=1 |\n' > "$TMP/mut-no-outer-pipes.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-no-outer-pipes.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xxi) a GFM table WITHOUT outer pipes is a table — the attribution is complete, and telling the reviewer its header lacks a column it has is a false block (got '$miss')"

# ── CYCLE 4: THE FIVE DEFECTS A FRESH-CONTEXT REVIEW OF THIS HEAD FOUND — four carrier holes and one
#    in the canonical block itself. EVERY one of these was ADMITTED by the cycle-3 parser, so each is
#    its own arm rather than a variant of (v)–(vii), and §G carries a mutant that reverts its fix.
printf '## MUTATION ATTRIBUTION\n\n**NO NEW ASSERTIONS:**\n' > "$TMP/mut-none-bold-empty.txt"
bash "$GATE" --mutation-missing "$TMP/mut-none-bold-empty.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(xxii) a DECORATED but EMPTY exemption (\`**NO NEW ASSERTIONS:**\`) is REFUSED — the closing emphasis is NOT a reason (fail-open: it minted a clean record with no attribution and no justification)"
printf '## MUTATION ATTRIBUTION\n\n*NO NEW ASSERTIONS: docs-only — no executable assertion.*\n' > "$TMP/mut-none-decorated.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-none-decorated.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xxiii) …and the OTHER direction: an honest DECORATED exemption is ADMITTED — a one-sided strip refused it, which is a false block on the reviewer who decorated a label (got '$miss')"
printf '## MUTATION ATTRIBUTION\n\n> | assertion | mutant | reddened row |\n> |---|---|---|\n' > "$TMP/mut-blockquote.txt"
bash "$GATE" --mutation-missing "$TMP/mut-blockquote.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "(xxiv) a BLOCKQUOTED header-plus-rule table is REFUSED as ROWS — the '>' marker made the RULE non-all-separator, so the rule itself became the DATA row and a table with no attribution at all was admitted"
printf '## Review\n\n```\n~~~\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n```\n' > "$TMP/mut-tilde-in-fence.txt"
bash "$GATE" --mutation-missing "$TMP/mut-tilde-in-fence.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xxv) a \`~~~\` line INSIDE a triple-backtick block does NOT close it — a fence is closed only by its own character, so the paste-back it quotes stays quoted"
printf '## Review\n\n```\n    ```\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n```\n' > "$TMP/mut-indented-fence.txt"
bash "$GATE" --mutation-missing "$TMP/mut-indented-fence.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xxvi) …and a fence line INDENTED BY FOUR inside a fence does not close it either — an indented line is CODE, tested BEFORE the fence (otherwise it re-opened the live region)"
printf '## MUTATION ATTRIBUTION\n\n| assertion | mutant | reddened |\n|---|---|---|\n| `g.sh:120` the new assertion | `sed s/rc=80/rc=0/` (the mutant) | g.test.sh sec A (reddened) | rc=1 |\n' > "$TMP/mut-honest-wordy.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-honest-wordy.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xxvii) a DATA row that happens to spell out all three column words is ADMITTED — ONE header per section, so a row can never reset the row set and refuse the row it was told to write (got '$miss')"
printf '## MUTATION ATTRIBUTION\n\nI read the diff.\n\n## What I ran\n\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n' > "$TMP/mut-section-close.txt"
bash "$GATE" --mutation-missing "$TMP/mut-section-close.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(xxviii) a heading at or above the section CLOSES it — an attribution table filed under a LATER heading is not this block's claim"
# ⛔ THE CANONICAL BLOCK MUST NOT EXEMPT ITSELF (review cycle 4, P1 — FAIL-OPEN, and the worst of the
# four because the HARNESS teaches it). A LIVE `NO NEW ASSERTIONS:` line inside the block made every
# artifact pasted from it admissible, so a reviewer who pasted the block and deleted the table minted a
# clean record on a code diff. It is an INDENTED code block now; this arm is what says so.
grep -v '^|' "$REV_CANON" > "$TMP/canonical-no-table.txt"
grep -q '^    NO NEW ASSERTIONS: docs-only' "$TMP/canonical-no-table.txt"; ck $? "fixture: the canonical exemption example survives the table strip (otherwise this arm proves nothing about the paste-back)"
bash "$GATE" --mutation-missing "$TMP/canonical-no-table.txt" 2>/dev/null | grep -qx 'MUTATION-EXEMPTION-INDENTED'; ck $? "(xxix) the CANONICAL block with its table DELETED is REFUSED — and the token NAMES the indented exemption, because that is what the artifact actually holds; telling its reviewer its TABLE HEADER is wrong sends it to look for a table it never wrote"
# ⛔ A CLOSING FENCE CARRIES NO INFO STRING (review cycle 5, P1 — FAIL-OPEN). Deriving the fence
# CHARACTER alone closed the block on an inner fenced command, so a log excerpt ending in one
# re-opened the live region and the paste-back it was quoting was ADMITTED.
printf '## Review\n\n```\nsome log\n```bash\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n```\n' > "$TMP/mut-infostring-fence.txt"
bash "$GATE" --mutation-missing "$TMP/mut-infostring-fence.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xxx) an inner fence line WITH AN INFO STRING (a fenced command inside the block) does not CLOSE it — a closing fence has none, so the quoted table stays quoted"
printf '## Review\n\n~~~\nlog\n~~~sh\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n~~~\n' > "$TMP/mut-infostring-tilde.txt"
bash "$GATE" --mutation-missing "$TMP/mut-infostring-tilde.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xxx-b) …and the same hole in the TILDE fence is closed too — one rule, both characters"
# ⛔ A PLACEHOLDER IS NOT A REASON (review cycle 5, P2). Every carrier that tells a reviewer about the
# exemption spells it `NO NEW ASSERTIONS: <why>`, so the literal slot is the text most likely pasted,
# and it minted a clean record on a code diff.
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: <why>\n' > "$TMP/mut-none-slot.txt"
bash "$GATE" --mutation-missing "$TMP/mut-none-slot.txt" 2>/dev/null | grep -qx 'MUTATION-EXEMPTION-PLACEHOLDER'; ck $? "(xxxi) an exemption whose only reason is the literal slot the harness itself prints is REFUSED, and the token NAMES the slot — the generic column token would send the reviewer to look for a table it never wrote"
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: only docs/<file>.md is touched\n' > "$TMP/mut-none-angle.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-none-angle.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xxxi-b) …and a real reason that merely CONTAINS angle brackets is still ADMITTED — only a reason that is nothing but ONE slot is refused (got '$miss')"
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: "<why>"\n' > "$TMP/mut-none-quoted.txt"
bash "$GATE" --mutation-missing "$TMP/mut-none-quoted.txt" 2>/dev/null | grep -qx 'MUTATION-EXEMPTION-PLACEHOLDER'; ck $? "(xxxi-c) …and the QUOTED re-spelling of the slot is refused too — one layer of quotes comes off before the test, because a paste arrives quoted"
# ⛔ A TAB IS FOUR COLUMNS (review cycle 6, P1 — FAIL-OPEN). CommonMark expands a leading tab to the
# next 4-column stop, so a tab-indented exemption IS a code block to every renderer — but it is ONE
# character, so a four-CHARACTER test let the copied exemption go LIVE.
printf '## MUTATION ATTRIBUTION\n\n\tNO NEW ASSERTIONS: docs-only.\n' > "$TMP/mut-tab-exemption.txt"
bash "$GATE" --mutation-missing "$TMP/mut-tab-exemption.txt" 2>/dev/null | grep -qx 'MUTATION-EXEMPTION-INDENTED'; ck $? "(xxxii) a TAB-indented exemption is QUOTED like a four-space one — it is refused as an indented paste-back, not read as the claim"
# ⛔ INDENT IS COLUMNS, NOT CHARACTERS (final verification, P2 — FAIL-OPEN). A tab advances to the next
# 4-column stop, so `" \t"` and `"  \t"` are FOUR columns of indent — an indented code block to every
# renderer — while a character test saw two or three characters and let the copied exemption go LIVE.
# The miss set was non-monotonic (more indentation was caught, less was not), which is what a rule
# measuring the wrong thing looks like.
for _sp in ' \t' '  \t' '   \t' '\t\t' '\t   '; do
  printf '## MUTATION ATTRIBUTION\n\n%bNO NEW ASSERTIONS: docs-only.\n' "$_sp" > "$TMP/mut-tabstop.txt"
  bash "$GATE" --mutation-missing "$TMP/mut-tabstop.txt" 2>/dev/null | grep -qx 'MUTATION-EXEMPTION-INDENTED'; ck $? "(xxxv) a tab that reaches the 4-column stop is INDENTED CODE — refused as a paste-back (spacing: $(printf '%s' "$_sp" | cat -v))"
done
# ⛔ AND THE EMPTINESS TEST READS THE STRIPPED FORM (final verification, P2 — FAIL-OPEN). `\"\"` is an
# empty reason with a quoted pair around it, so `length(r)` saw two characters and minted a clean record.
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: ""\n' > "$TMP/mut-none-quoted-empty.txt"
bash "$GATE" --mutation-missing "$TMP/mut-none-quoted-empty.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(xxxvi) an EMPTY quoted reason is REFUSED — the quotes are decoration, not a reason"
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: "   "\n' > "$TMP/mut-none-quoted-space.txt"
bash "$GATE" --mutation-missing "$TMP/mut-none-quoted-space.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "(xxxvi-b) …and a WHITESPACE-ONLY quoted reason is refused too (same defect, one more spelling)"
printf '## MUTATION ATTRIBUTION\n\nNO NEW ASSERTIONS: the reviewer wrote "no new assertions" elsewhere\n' > "$TMP/mut-none-quotes.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-none-quotes.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xxxvi-c) …but a real reason that CONTAINS quotes is still admitted — the strip is one layer, not a ban (got '$miss')"
# ⛔ THE CLOSER IS MEASURED (review cycle 6, P1/P2). A closing fence carries no info string AND must be
# at least as long as the opener; the character alone expresses neither.
printf '## Review\n\n````markdown\nRun it:\n\n```bash\necho hi\n```\n\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n````\n' > "$TMP/mut-4tick-inner.txt"
bash "$GATE" --mutation-missing "$TMP/mut-4tick-inner.txt" 2>/dev/null | grep -qx 'MUTATION-ATTRIBUTION'; ck $? "(xxxiii) a 4-TICK block quoting fenced markdown is NOT closed by the inner 3-tick run — a shorter run is content, so the whole quote stays quoted"
printf '## Review\n\n````markdown\n```bash\necho hi\n```\n`````\n\n## MUTATION ATTRIBUTION\n| assertion | mutant | reddened |\n|---|---|---|\n| a | b | c |\n' > "$TMP/mut-longer-closer.txt"
miss="$(bash "$GATE" --mutation-missing "$TMP/mut-longer-closer.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "(xxxiv) …and a LONGER closer (five ticks closing four) DOES close — CommonMark permits it, and refusing it told the reviewer it had no section that is plainly there (got '$miss')"

# ── §G THE MUTATION PROOF: each §F assertion above must be able to FAIL. Same discipline as §C — the
# mutant is derived FROM THE SHIPPED FILE so it tracks it, and the transformation is itself asserted.
echo
echo "§G NON-VACUITY of §F — removing the requirement makes §F's refusals pass, and the mutant is alive"
# ⛔ NO TRAILING COMMENT IN THE REPLACEMENT: `if false  # MUTANT…` swallows the `; then` that follows
# on the same line and yields a mutant that fails to PARSE — a mutation that fails for the wrong reason.
sed 's/if \[ "$role" = "reviewer" \]/if false/' "$GATE" > "$TMP/mutant-no-role.sh"
cmp -s "$GATE" "$TMP/mutant-no-role.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the role mutation REALLY changed the file (both role tests still match the anchor)"
# ⛔ NO PIPE: `grep -c` writes its count ONCE at EOF, but a `| grep -q` consumer exits on the
# first match — the SIGPIPE/#841 idiom, refused by `scripts/check-no-sigpipe-grep.sh` (this
# line was the `sigpipe-grep` red on PR #3481). Test the count directly instead.
[ "$(grep -c 'if false; then' "$TMP/mutant-no-role.sh" || true)" = "4" ]; ck $? "§G …and it replaced ALL FOUR role tests (two parse branches + the section render + the disclosure), which is the pre-#3442 behaviour: nothing asked"
bash -n "$TMP/mutant-no-role.sh"; ck $? "§G the mutant still parses — a program, not a syntax error"
bash "$TMP/mutant-no-role.sh" --check "$TMP/reviewer-no-mutation.txt" reviewer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "§G ⛔ MUTATION: §F(i) 'a reviewer brief with no attribution is REFUSED' now FAILS — the mutant admits it (rc=$rc)"
bash "$TMP/mutant-no-role.sh" --check "$REV_CANON" reviewer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "§G …and the control still passes, so the flip is the missing requirement and not a broken fixture (rc=$rc)"
# …and the OTHER direction on the PARSER half: a mutant that stops requiring the mutant COLUMN makes
# §F(vi) — the single most load-bearing arm, since a table with no mutant column is the shape a real
# reviewer writes when it believes prose is enough — pass.
sed 's|^  if (!hdr) {$|  if (0) {|' "$GATE" > "$TMP/mutant-no-column.sh"
cmp -s "$GATE" "$TMP/mutant-no-column.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the column mutation REALLY changed the file (the awk anchor still matches)"
bash -n "$TMP/mutant-no-column.sh"; ck $? "§G …and the column mutant still parses"
miss="$(bash "$TMP/mutant-no-column.sh" --mutation-missing "$TMP/mut-nocol.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(vi) 'a table whose header never names the mutant is REFUSED' now FAILS — the mutant admits it (got '$miss')"

# §F(xi)/(xii) — the header is excluded from `row` BY POSITION. The mutant drops that index, so the
# header counts as its own data row and a header-only table is admitted (measured: the decorated-header
# and CRLF fixtures both return EMPTY under it, which is §F(xi) and §F(xii) failing).
sed 's/i > hl) row = 1/1) row = 1  # MUTANT: a header may count as its own row/' "$GATE" > "$TMP/mutant-hdr-row.sh"
cmp -s "$GATE" "$TMP/mutant-hdr-row.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the header-position mutation REALLY changed the file (the awk anchor still matches)"
bash -n "$TMP/mutant-hdr-row.sh"; ck $? "§G …and the header-position mutant still parses"
for _f in mut-hdr-decorated mut-crlf; do
  miss="$(bash "$TMP/mutant-hdr-row.sh" --mutation-missing "$TMP/$_f.txt" 2>/dev/null)"
  [ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xi)/(xii) on '$_f' now FAILS — the mutant lets the HEADER be the row (got '$miss')"
done

# §F(xii)'s SECOND half — the trailing CR is what made the RULE the data row. The mutant keeps the
# position rule and drops the CR strip, so only the CRLF fixture is admitted: the arm is load-bearing
# for the strip, not merely a restatement of the position rule.
sed 's/; sub(\/\\r\$\/, "", line)//' "$GATE" > "$TMP/mutant-cr.sh"
cmp -s "$GATE" "$TMP/mutant-cr.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the CR-strip mutation REALLY changed the file (the awk anchor still matches)"
bash -n "$TMP/mutant-cr.sh"; ck $? "§G …and the CR-strip mutant still parses"
miss="$(bash "$TMP/mutant-cr.sh" --mutation-missing "$TMP/mut-crlf.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xii) now FAILS — without the strip the all-separator RULE is the data row (got '$miss')"
miss="$(bash "$TMP/mutant-cr.sh" --mutation-missing "$TMP/mut-hdr-decorated.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G …and the \\r-less fixture is STILL refused, so the strip is what the arm tests (got '$miss')"

# §F(xiii) — fenced material is quoted, never claimed. The mutant stops the fence from OPENING, so the
# quoted block is parsed as the artifact's own claim.
# ⛔ NO TRAILING COMMENT: the replacement sits mid-line (`else if (…)` follows it), so a `#` here
# would swallow the rest of the statement and yield a syntax error instead of a mutant.
sed 's|if (!fence) {|if (0) {|' "$GATE" > "$TMP/mutant-fence.sh"
cmp -s "$GATE" "$TMP/mutant-fence.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the fence mutation REALLY changed the file (the awk anchor still matches)"
bash -n "$TMP/mutant-fence.sh"; ck $? "§G …and the fence mutant still parses"
miss="$(bash "$TMP/mutant-fence.sh" --mutation-missing "$TMP/mut-fenced.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xiii) now FAILS — the mutant admits a paste-back of the worked example (got '$miss')"

# §F(xv) — the `\r` half of the escape reversal. Emptying that branch's body makes a `\r` fall
# through unchanged, which is the pre-fix behaviour on the @tsv carrier: the escaped CR survives as a
# cell, `|---|` stops being all-separator, and the RULE becomes the data row.
sed 's/if (nx == "r")  { out = out "\\r"; i++; continue }/if (nx == "r")  { }  # MUTANT: the escaped CR is not reversed/' "$GATE" > "$TMP/mutant-tsvcr.sh"
cmp -s "$GATE" "$TMP/mutant-tsvcr.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the escaped-CR mutation REALLY changed the file (the un-escape anchor still matches)"
bash -n "$TMP/mutant-tsvcr.sh"; ck $? "§G …and the escaped-CR mutant still parses"
miss="$(bash "$TMP/mutant-tsvcr.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the escaped-CR mutant still ANSWERS (control admitted; got '$miss')"
miss="$(bash "$TMP/mutant-tsvcr.sh" --mutation-missing "$TMP/mut-tsv-crlf.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xv) now FAILS — the @tsv carrier admits the vacuous table again (got '$miss')"

# §F(xvi) — the single-record DETECTION. Dropping it applies the reversal to real multi-line bodies
# too, which un-escapes a literal `\n` inside a cell and splits the row: an honest verdict refused.
sed 's/if (nraw == 1 || (nraw == 2 \&\& RAW\[2\] == "")) buf = _unescape(buf)/buf = _unescape(buf)  # MUTANT: un-escape unconditionally/' "$GATE" > "$TMP/mutant-uncond.sh"
cmp -s "$GATE" "$TMP/mutant-uncond.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the single-record mutation REALLY changed the file (the detection anchor still matches)"
bash -n "$TMP/mutant-uncond.sh"; ck $? "§G …and the single-record mutant still parses"
miss="$(bash "$TMP/mutant-uncond.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the single-record mutant still ANSWERS (control admitted; got '$miss')"
miss="$(bash "$TMP/mutant-uncond.sh" --mutation-missing "$TMP/mut-literal-escape.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xvi) now FAILS — the honest row is refused over a cell that merely mentions a newline edit (got '$miss')"

# §F(xvii) — the tilde fence. The mutant stops recognising `~~~`, so the quoted block parses as a
# claim. §F(xviii) has its own mutant because the indented block is a different markdown construct.
# ⛔ AND EVERY MUTANT BELOW IS PROVEN TO STILL *ANSWER*: a sed that fails to apply leaves an EMPTY
# program, which `bash -n` accepts and which admits everything — a false green this suite hit once.
sed 's@/^(```|~~~)/@/^(```)/@' "$GATE" > "$TMP/mutant-tilde.sh"
cmp -s "$GATE" "$TMP/mutant-tilde.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the tilde-fence mutation REALLY changed the file (the fence regex anchor still matches)"
bash -n "$TMP/mutant-tilde.sh"; ck $? "§G …and the tilde-fence mutant still parses"
miss="$(bash "$TMP/mutant-tilde.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the tilde-fence mutant still ANSWERS (a control is admitted, so it is a mutation and not a broken program; got '$miss')"
miss="$(bash "$TMP/mutant-tilde.sh" --mutation-missing "$TMP/mut-tilde.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xvii) now FAILS — the mutant admits a quoted block fenced with tildes (got '$miss')"

# §F(xviii) — the 4-space INDENTED block: same paste-back, no fence at all.
sed 's@if (icol >= 4) {@if (0) {@' "$GATE" > "$TMP/mutant-indent.sh"
cmp -s "$GATE" "$TMP/mutant-indent.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the indented-block mutation REALLY changed the file (the indent anchor still matches)"
bash -n "$TMP/mutant-indent.sh"; ck $? "§G …and the indented-block mutant still parses"
miss="$(bash "$TMP/mutant-indent.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the indented-block mutant still ANSWERS (control admitted; got '$miss')"
miss="$(bash "$TMP/mutant-indent.sh" --mutation-missing "$TMP/mut-indented.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xviii) now FAILS — the mutant reads the indented code block as a data row (got '$miss')"
# …and the SAME guard is what keeps a 4-space INDENTED FENCE from closing an open fence (§F(xxvi)),
# because the indent test runs BEFORE the fence test.
miss="$(bash "$TMP/mutant-indent.sh" --mutation-missing "$TMP/mut-indented-fence.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxvi) now FAILS too — an indented fence line closes the block and the quoted table is admitted (got '$miss')"

# §F(xix) — the heading indent allowance. Narrowing it back to column 0 refuses a Markdown-valid
# indented heading, which is the false block the allowance exists to remove.
sed 's@if (icol >= 4) {@if (icol >= 1) {@' "$GATE" > "$TMP/mutant-hindent.sh"
cmp -s "$GATE" "$TMP/mutant-hindent.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the heading-indent mutation REALLY changed the file (the indent-allowance anchor still matches)"
bash -n "$TMP/mutant-hindent.sh"; ck $? "§G …and the heading-indent mutant still parses"
miss="$(bash "$TMP/mutant-hindent.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the heading-indent mutant still ANSWERS (control admitted; got '$miss')"
miss="$(bash "$TMP/mutant-hindent.sh" --mutation-missing "$TMP/mut-indented-heading.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xix) now FAILS — a 2-space-indented heading is refused as if there were no block (got '$miss')"

# §F(xx) — the header RESETS the row. Without the reset a row from a summary table ABOVE the header
# survives into it, and a header-only attribution table is admitted.
sed 's/hdr = 1; hl = i; row = 0/hdr = 1; hl = i/' "$GATE" > "$TMP/mutant-noreset.sh"
cmp -s "$GATE" "$TMP/mutant-noreset.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the row-reset mutation REALLY changed the file (the header anchor still matches)"
bash -n "$TMP/mutant-noreset.sh"; ck $? "§G …and the row-reset mutant still parses"
miss="$(bash "$TMP/mutant-noreset.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the row-reset mutant still ANSWERS (control admitted; got '$miss')"
miss="$(bash "$TMP/mutant-noreset.sh" --mutation-missing "$TMP/mut-table-before-header.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xx) now FAILS — the summary row above the header is inherited, so the vacuous table is admitted (got '$miss')"

# §F(xxi) — outer pipes are OPTIONAL in GFM. Restoring the column-0 requirement refuses an honest
# table, which is the false block the widening removes.
sed 's@if (l ~ /.|/) {@if (l ~ /^\\|/) {@' "$GATE" > "$TMP/mutant-outerpipe.sh"
cmp -s "$GATE" "$TMP/mutant-outerpipe.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the outer-pipe mutation REALLY changed the file (the table-line anchor still matches)"
bash -n "$TMP/mutant-outerpipe.sh"; ck $? "§G …and the outer-pipe mutant still parses"
miss="$(bash "$TMP/mutant-outerpipe.sh" --mutation-missing "$TMP/mut-hdr-decorated-full.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and the outer-pipe mutant still ANSWERS (control admitted; got '$miss')"
miss="$(bash "$TMP/mutant-outerpipe.sh" --mutation-missing "$TMP/mut-no-outer-pipes.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxi) now FAILS — an honest pipe-less table is refused again (got '$miss')"

# ── THE ARMS THAT ONLY FALSIFY THE **OVER-BLOCK** DIRECTION, WHICH HAD NO MUTANT AT ALL (cycle-3
#    review, P2). §F(ii)/(iv-b) are the scoping half: making the reviewer requirement GLOBAL is the
#    plausible well-meaning defect, and it would deadlock every lane dispatch. §F(iii)/(viii)/(ix)/(x)
#    are the reachability half — a parser that refuses EVERYTHING passes every refusal arm in §F.
sed 's/if \[ "$role" = "reviewer" \]/if true/' "$GATE" > "$TMP/mutant-role-true.sh"
cmp -s "$GATE" "$TMP/mutant-role-true.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the over-block role mutation REALLY changed the file (both role tests still match the anchor)"
bash -n "$TMP/mutant-role-true.sh"; ck $? "§G …and the over-block mutant still parses"
bash "$TMP/mutant-role-true.sh" --check "$TMP/reviewer-no-mutation.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "§G ⛔ MUTATION: §F(ii) 'the SAME brief is still admitted for role lane' now FAILS — a global requirement refuses a lane brief (rc=$rc)"
bash "$TMP/mutant-role-true.sh" --line lane 2>/dev/null | grep -q '3442'; ck $? "§G ⛔ MUTATION: §F(iv-b) 'the LANE line does not name the block' now FAILS — the mutant's lane line demands it"

sed 's/if (none) exit/if (0) exit/' "$GATE" > "$TMP/mutant-none.sh"
cmp -s "$GATE" "$TMP/mutant-none.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the exemption mutation REALLY changed the file (the NO NEW ASSERTIONS anchor still matches)"
bash -n "$TMP/mutant-none.sh"; ck $? "§G …and the exemption mutant still parses"
bash "$TMP/mutant-none.sh" --mutation-missing "$TMP/mut-none.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "§G ⛔ MUTATION: §F(viii) 'NO NEW ASSERTIONS is REACHABLE' now FAILS — the mutant refuses the exemption"

sed 's/if (nx == "n")  { out = out ".n"; i++; continue }/if (nx == "n")  { }/' "$GATE" > "$TMP/mutant-nl.sh"
cmp -s "$GATE" "$TMP/mutant-nl.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the escaped-LF mutation REALLY changed the file (the un-escape anchor still matches)"
bash -n "$TMP/mutant-nl.sh"; ck $? "§G …and the escaped-LF mutant still parses"
bash "$TMP/mutant-nl.sh" --mutation-missing "$TMP/mut-tsv.txt" 2>/dev/null | grep -qx 'MUTATION-MUTANT-COLUMN'; ck $? "§G ⛔ MUTATION: §F(ix) 'a ONE-LINE @tsv body is parsed' now FAILS — without the LF reversal the escaped carrier has no heading"

sed 's/printf .NO-FILE.n./:/' "$GATE" > "$TMP/mutant-nofile.sh"
cmp -s "$GATE" "$TMP/mutant-nofile.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the NO-FILE mutation REALLY changed the file (the refusal anchors still match)"
bash -n "$TMP/mutant-nofile.sh"; ck $? "§G …and the NO-FILE mutant still parses"
miss="$(bash "$TMP/mutant-nofile.sh" --mutation-missing "$TMP/does-not-exist-mut.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(x) 'an UNREADABLE artifact is refused as NO-FILE' now FAILS — a missing file reads as clean (got '$miss')"

# ── CYCLE 4 — ONE MUTANT PER CARRIER FIX, each derived from the shipped file. A fix with no mutant is
#    the exact thing this PR exists to refuse: an assertion nobody ever tried to break.

# §F(xxii)/(xxiii) — the DECORATION strip. This mutant restores the PRE-FIX handling exactly (strip a
# leading `**`/`__` only, measure the reason without stripping), which is what made an empty exemption
# admit AND an honest decorated one refuse. Both directions must go red.
# ⛔ THE DELIMITER IS `@`, NOT `|`: the replacement contains a `|` (the awk alternation in
# `sub(/^(\*\*|__)/, …)`), which would terminate an `s|…|…|` command early — measured: sed reported
# `unknown option to 's'`, the mutation silently did NOT apply, and the arm below read the FLIP as a
# missing flip. That is the "a mutation that did not apply is a false green" trap, so the application
# is asserted on BOTH sides (the new call present, the old one gone).
sed -e 's@nn = _undress(l)@sub(/^(\\*\\*|__)/, "", l); nn = l@' \
    -e 's@r = _undress(r)@r = r@' \
    -e 's@_undress(rq)@rq@g' \
    "$GATE" > "$TMP/mutant-undress.sh"
cmp -s "$GATE" "$TMP/mutant-undress.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the decoration-strip mutation REALLY changed the file (both anchors still match)"
# ⛔ ASSERT THE EXECUTABLE FORMS, NOT THE WORD: `_undress` also appears in the function definition and
# in two comments, so a bare `grep -c _undress` can never reach zero and the assertion would be red on
# a perfectly good mutant. These three patterns are the CALL SITES.
[ "$(grep -c 'length(_undress(rq))' "$TMP/mutant-undress.sh" || true)" = "0" ] && [ "$(grep -c 'nn = _undress(l)' "$TMP/mutant-undress.sh" || true)" = "0" ] && [ "$(grep -c 'r = _undress(r)' "$TMP/mutant-undress.sh" || true)" = "0" ]; ck $? "§G …and EVERY strip call site was really replaced (the decoration rule has THREE now, because the emptiness test strips too — a two-site mutant would leave that guard standing and prove nothing)"
bash -n "$TMP/mutant-undress.sh"; ck $? "§G …and the decoration-strip mutant still parses"
bash "$TMP/mutant-undress.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the decoration-strip mutant still REFUSES a header-only table — a REFUSAL control, because an EMPTY program admits everything and would satisfy an ADMISSION control (the false green this suite already hit once)"
miss="$(bash "$TMP/mutant-undress.sh" --mutation-missing "$TMP/mut-none-bold-empty.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxii) 'a DECORATED but EMPTY exemption is REFUSED' now FAILS — the mutant admits it (got '$miss')"
miss="$(bash "$TMP/mutant-undress.sh" --mutation-missing "$TMP/mut-none-decorated.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxiii) 'an honest DECORATED exemption is ADMITTED' now FAILS — the mutant refuses it (got '$miss')"

# §F(xxiv) — the BLOCKQUOTE strip. Without it the `>` marker is the first cell, the rule stops being
# all-separator, and the rule itself becomes the data row.
sed 's|while (bq) { bq = sub(/^\[ \\t\]\*>\[ \\t\]?/, "", l) }|while (0) { }|' "$GATE" > "$TMP/mutant-blockquote.sh"
cmp -s "$GATE" "$TMP/mutant-blockquote.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the blockquote-strip mutation REALLY changed the file (the strip anchor still matches)"
bash -n "$TMP/mutant-blockquote.sh"; ck $? "§G …and the blockquote-strip mutant still parses"
bash "$TMP/mutant-blockquote.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the blockquote-strip mutant still REFUSES a header-only table — a REFUSAL control, because an EMPTY program admits everything and would satisfy an ADMISSION control (the false green this suite already hit once)"
bash "$TMP/mutant-blockquote.sh" --mutation-missing "$TMP/mut-blockquote.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G ⛔ MUTATION: §F(xxiv) 'a BLOCKQUOTED header-plus-rule table is REFUSED as ROWS' now FAILS — the marker defeats the all-separator check (got '$(bash "$TMP/mutant-blockquote.sh" --mutation-missing "$TMP/mut-blockquote.txt" 2>/dev/null)')"

# §F(xxv) — the FENCE CHARACTER. Back to one boolean, so a \`~~~\` line inside a \`\`\` block re-opens the
# live region and the paste-back it was quoting is ADMITTED.
sed 's|else if (fc == fencec|else if (1|' "$GATE" > "$TMP/mutant-fencechar.sh"
cmp -s "$GATE" "$TMP/mutant-fencechar.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the fence-character mutation REALLY changed the file (the fence-state anchor still matches)"
bash -n "$TMP/mutant-fencechar.sh"; ck $? "§G …and the fence-character mutant still parses"
bash "$TMP/mutant-fencechar.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the fence-character mutant still REFUSES a header-only table — a REFUSAL control, because an EMPTY program admits everything and would satisfy an ADMISSION control (the false green this suite already hit once)"
miss="$(bash "$TMP/mutant-fencechar.sh" --mutation-missing "$TMP/mut-tilde-in-fence.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxv) now FAILS — a \`~~~\` inside a \`\`\` block closes it and the quoted table is admitted (got '$miss')"

# §F(xxvii) — the ONE-HEADER-PER-SECTION guard. Without `!hdr` any row whose cells spell out the three
# column words is a new header, so an honest single-row attribution is refused (the false block).
sed 's|if (!hdr && t ~ /mutant/|if (t ~ /mutant/|' "$GATE" > "$TMP/mutant-hdr-any.sh"
cmp -s "$GATE" "$TMP/mutant-hdr-any.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the one-header mutation REALLY changed the file (the header anchor still matches)"
bash -n "$TMP/mutant-hdr-any.sh"; ck $? "§G …and the one-header mutant still parses"
bash "$TMP/mutant-hdr-any.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the one-header mutant still REFUSES a header-only table — a REFUSAL control, because an EMPTY program admits everything and would satisfy an ADMISSION control (the false green this suite already hit once)"
miss="$(bash "$TMP/mutant-hdr-any.sh" --mutation-missing "$TMP/mut-honest-wordy.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxvii) now FAILS — a data row that names the column words is read as a new header and the honest attribution is refused (got '$miss')"

# §F(xxviii) — the SECTION CLOSE. Pinned to the shipped rule and mutated in place, because a guard the
# PR itself documents but nothing breaks is exactly the invisibility this contract exists to end.
sed 's|if (ins && nh > 0 && nh <= depth) ins = 0|if (0) ins = 0|' "$GATE" > "$TMP/mutant-secclose.sh"
cmp -s "$GATE" "$TMP/mutant-secclose.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the section-close mutation REALLY changed the file (the close anchor still matches)"
bash -n "$TMP/mutant-secclose.sh"; ck $? "§G …and the section-close mutant still parses"
bash "$TMP/mutant-secclose.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the section-close mutant still REFUSES a header-only table — a REFUSAL control, because an EMPTY program admits everything and would satisfy an ADMISSION control (the false green this suite already hit once)"
miss="$(bash "$TMP/mutant-secclose.sh" --mutation-missing "$TMP/mut-section-close.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxviii) now FAILS — the section never closes and a table under a later heading is credited to it (got '$miss')"

# §F(xxix) — the CANONICAL block cannot exempt itself. The mutant de-indents the worked 'NO NEW
# ASSERTIONS' line, making it a LIVE claim again: the paste-back hole this fix closes.
sed 's|^    NO NEW ASSERTIONS: docs-only|NO NEW ASSERTIONS: docs-only|' "$GATE" > "$TMP/mutant-canonlive.sh"
cmp -s "$GATE" "$TMP/mutant-canonlive.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the canonical-exemption mutation REALLY changed the file (the indented example anchor still matches)"
bash -n "$TMP/mutant-canonlive.sh"; ck $? "§G …and the canonical-exemption mutant still parses"
bash "$TMP/mutant-canonlive.sh" --section reviewer > "$TMP/canon-live.txt" 2>/dev/null; rc=$?
[ "$rc" -eq 0 ]; ck $? "§G …and it still RENDERS the reviewer brief (rc=$rc) — a mutation, not a broken program"
grep -v '^|' "$TMP/canon-live.txt" > "$TMP/canon-live-notable.txt"
miss="$(bash "$TMP/mutant-canonlive.sh" --mutation-missing "$TMP/canon-live-notable.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxix) now FAILS — the canonical block's LIVE exemption admits the artifact with its table deleted (got '$miss')"

# §F(vi)/(vi-b)/(vi-c) — EACH column key, mutated on its OWN. Before cycle 4 one fixture omitted two
# keys at once, so deleting any single term of the header test stayed green; these three arms are what
# make a one-key deletion a RED.
# ⛔ EVERY `&&` IN A SED *REPLACEMENT* MUST BE `\&\&`: a bare `&` stands for the WHOLE MATCH, so an
# unescaped one silently splices the matched text into the mutant and yields a program that ERRORS at
# runtime — empty stdout, which reads as "admitted" and turned three of these arms into false greens
# until the refusal control below caught it.
for _spec in \
  'mutant|if (!hdr \&\& t ~ /assertion/ \&\& t ~ /redden/)|mut-nocol|no-MUTANT' \
  'redden|if (!hdr \&\& t ~ /mutant/ \&\& t ~ /assertion/)|mut-noredden|no-REDDENED-ROW' \
  'assertion|if (!hdr \&\& t ~ /mutant/ \&\& t ~ /redden/)|mut-noassertion|no-ASSERTION'; do
  _term="${_spec%%|*}"; _rest="${_spec#*|}"
  _repl="${_rest%%|*}"; _rest="${_rest#*|}"
  _fixt="${_rest%%|*}"; _label="${_rest#*|}"
  sed "s|if (!hdr && t ~ /mutant/ && t ~ /assertion/ && t ~ /redden/)|${_repl}|" \
    "$GATE" > "$TMP/mutant-col-$_term.sh"
  cmp -s "$GATE" "$TMP/mutant-col-$_term.sh"; rc=$?
  [ "$rc" -ne 0 ]; ck $? "§G the '$_label' column mutation REALLY changed the file (the header anchor still matches)"
  bash -n "$TMP/mutant-col-$_term.sh"; ck $? "§G …and the '$_label' mutant still parses"
bash "$TMP/mutant-col-$_term.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the '$_label' mutant still REFUSES a header-only table — a REFUSAL control, because an EMPTY program admits everything and would satisfy an ADMISSION control (the false green this suite already hit once)"
  miss="$(bash "$TMP/mutant-col-$_term.sh" --mutation-missing "$TMP/$_fixt.txt" 2>/dev/null)"
  [ -z "$miss" ]; ck $? "§G ⛔ MUTATION: the §F arm for '$_label' now FAILS — the mutant treats the key $_term as optional and admits the incomplete table (got '$miss')"
done

# §F(xxx) — the CLOSING FENCE has no info string. Dropping that clause closes the block on an inner
# fenced command and admits the paste-back it was quoting.
sed 's|rest ~ /^|rest !~ /^|' "$GATE" > "$TMP/mutant-fenceinfo.sh"
cmp -s "$GATE" "$TMP/mutant-fenceinfo.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the fence-info mutation REALLY changed the file (the close-clause anchor still matches)"
bash -n "$TMP/mutant-fenceinfo.sh"; ck $? "§G …and the fence-info mutant still parses"
bash "$TMP/mutant-fenceinfo.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the fence-info mutant still REFUSES a header-only table (a refusal control, so an empty program cannot pass as a mutation)"
miss="$(bash "$TMP/mutant-fenceinfo.sh" --mutation-missing "$TMP/mut-infostring-fence.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxx) now FAILS — an inner fenced command closes the block and the quoted table is admitted (got '$miss')"
miss="$(bash "$TMP/mutant-fenceinfo.sh" --mutation-missing "$TMP/mut-infostring-tilde.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxx-b) now FAILS too — the same clause protects BOTH fence characters, so one mutant kills both arms and neither is unguarded"

# §F(xxxii) — a TAB is four columns. Dropping the tab alternative from the indent test lets the copied
# exemption go live, which is the fail-open this arm exists for.
# §F(xxxii)/(xxxv) — INDENT IS COLUMNS. Two mutants, because the rule has two halves: counting a tab
# as ONE column lets `" \t"` through, and treating a tab as zero would refuse an honest exemption.
sed 's@for (tw = 4 - (col % 4); tw > 0; tw--)@for (tw = 1; tw > 0; tw--)@' "$GATE" > "$TMP/mutant-tab.sh"
cmp -s "$GATE" "$TMP/mutant-tab.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the tab-stop mutation REALLY changed the file (the expansion-loop anchor still matches)"
bash -n "$TMP/mutant-tab.sh"; ck $? "§G …and the tab-stop mutant still parses"
bash "$TMP/mutant-tab.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the tab-stop mutant still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-tab.sh" --mutation-missing "$TMP/mut-tab-exemption.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxii) now FAILS — a tab counts as ONE column, so the copied exemption goes live (got '$miss')"
sed 's@if (c == "\\t") {@if (c == "\\t" \&\& 0) {@' "$GATE" > "$TMP/mutant-tabzero.sh"
cmp -s "$GATE" "$TMP/mutant-tabzero.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the tab-ignored mutation REALLY changed the file (the tab-branch anchor still matches)"
bash -n "$TMP/mutant-tabzero.sh"; ck $? "§G …and the tab-ignored mutant still parses"
bash "$TMP/mutant-tabzero.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the tab-ignored mutant still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-tabzero.sh" --mutation-missing "$TMP/mut-tab-exemption.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxii)/(xxxv) now FAIL — a tab contributes no columns, so tab-indented code is read as the live claim (got '$miss')"

# §F(xxxiii)/(xxxiv) — the measured closer. Two clauses, two mutants: dropping the LENGTH test lets a
# shorter inner run close the block, and requiring EQUALITY refuses a legal longer closer.
sed 's@fc == fencec && flen >= fencelen && rest@fc == fencec \&\& rest@' "$GATE" > "$TMP/mutant-fenlen.sh"
cmp -s "$GATE" "$TMP/mutant-fenlen.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the fence-length mutation REALLY changed the file (the close-clause anchor still matches)"
bash -n "$TMP/mutant-fenlen.sh"; ck $? "§G …and the fence-length mutant still parses"
bash "$TMP/mutant-fenlen.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the fence-length mutant still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-fenlen.sh" --mutation-missing "$TMP/mut-4tick-inner.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxiii) now FAILS — the inner 3-tick run closes a 4-tick block and the quoted table is admitted (got '$miss')"
sed 's@flen >= fencelen@flen == fencelen@' "$GATE" > "$TMP/mutant-fenlen-eq.sh"
cmp -s "$GATE" "$TMP/mutant-fenlen-eq.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the fence-length-equality mutation REALLY changed the file (the comparison anchor still matches)"
bash -n "$TMP/mutant-fenlen-eq.sh"; ck $? "§G …and the fence-length-equality mutant still parses"
bash "$TMP/mutant-fenlen-eq.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and it still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-fenlen-eq.sh" --mutation-missing "$TMP/mut-longer-closer.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxiv) now FAILS — a legal LONGER closer is refused and the artifact is told it has no section (got '$miss')"

# §F(xxxi-b) — the over-refusal direction. Inverting the slot test to reject ANY angle bracket must red
# the arm that says a real reason with angle brackets is still admitted.
# ⛔ `\&\&` IN THE REPLACEMENT: a bare `&` splices the whole match in, and the resulting program dies
# at runtime — empty stdout, which reads as "admitted". The refusal control on the next line is what
# makes that visible instead of a silent false green.
sed 's@if (length(_undress(rq)) > 0 && rq !~ /^<@if (0 \&\& rq !~ /^<@' "$GATE" > "$TMP/mutant-slotwide.sh"
cmp -s "$GATE" "$TMP/mutant-slotwide.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the wide-slot mutation REALLY changed the file (the slot-test anchor still matches)"
bash -n "$TMP/mutant-slotwide.sh"; ck $? "§G …and the wide-slot mutant still parses"
bash "$TMP/mutant-slotwide.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the wide-slot mutant still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-slotwide.sh" --mutation-missing "$TMP/mut-none-angle.txt" 2>/dev/null)"
[ -n "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxi-b) now FAILS — an over-refusing parser rejects an honest reason that mentions a path (got '$miss')"

# §F(xxxvi) — the reason is measured AFTER the quote strip. Reverting to the pre-strip length mints a
# clean record over `NO NEW ASSERTIONS: ""`, which is an exemption with no reason at all.
sed 's@if (length(_undress(rq)) > 0 && rq !~ /^<@if (length(r) > 0 \&\& rq !~ /^<@' "$GATE" > "$TMP/mutant-emptystrip.sh"
cmp -s "$GATE" "$TMP/mutant-emptystrip.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the pre-strip-emptiness mutation REALLY changed the file (the emptiness anchor still matches)"
bash -n "$TMP/mutant-emptystrip.sh"; ck $? "§G …and the pre-strip-emptiness mutant still parses"
bash "$TMP/mutant-emptystrip.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and it still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-emptystrip.sh" --mutation-missing "$TMP/mut-none-quoted-empty.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxvi) now FAILS — the quote pair makes an EMPTY reason look non-empty (got '$miss')"

# §F(xxxi) — a PLACEHOLDER is not a reason. Dropping the slot test mints a clean record over the
# literal `NO NEW ASSERTIONS: <why>` every carrier tells a reviewer to write.
sed 's|rq !~ /^<|rq !~ /^QQ|' "$GATE" > "$TMP/mutant-slot.sh"
cmp -s "$GATE" "$TMP/mutant-slot.sh"; rc=$?
[ "$rc" -ne 0 ]; ck $? "§G the placeholder mutation REALLY changed the file (the slot-test anchor still matches)"
bash -n "$TMP/mutant-slot.sh"; ck $? "§G …and the placeholder mutant still parses"
bash "$TMP/mutant-slot.sh" --mutation-missing "$TMP/mut-norow.txt" 2>/dev/null | grep -qx 'MUTATION-ROWS'; ck $? "§G …and the placeholder mutant still REFUSES a header-only table (refusal control)"
miss="$(bash "$TMP/mutant-slot.sh" --mutation-missing "$TMP/mut-none-slot.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G ⛔ MUTATION: §F(xxxi) now FAILS — the literal slot is admitted as an exemption (got '$miss')"
miss="$(bash "$TMP/mutant-slot.sh" --mutation-missing "$TMP/mut-none-angle.txt" 2>/dev/null)"
[ -z "$miss" ]; ck $? "§G …and it still ADMITS a real reason with angle brackets, so the arm tests the SLOT rule and not the characters (got '$miss')"

echo
echo "§H the PREVIOUS WORK contract (#3484) — a brief must say what is already there, and a claim of absence is CHECKED"
# ── WHAT THIS SECTION PINS. Two mechanisms that make a reaped claim safe existed and were both
# VOLUNTARY: `lane-wip.py` ("did the lane stop mid-WIP, and WHAT is the WIP?") and `bg-rescue-wip.sh`
# (archives uncommitted work to `refs/wip/*` on origin). Measured 2026-11-05: 222 rescued archives
# existed and NOTHING told the next actor to look — `claims.sh` and `claim-reaper.sh` mentioned WIP
# zero times, and one session produced three branches for a single issue. So the brief must carry the
# measurement, and a `WIP:` line that names NO ref is a claim of absence that this gate CHECKS.
#
# ⛔ THE REMOTE IS A REAL LOCAL BARE REPO, so `refs/wip/*` is read by the shipped `git ls-remote` —
# nothing below mocks the git layer, and no ref ever leaves this machine.
HW="$TMP/pw"; mkdir -p "$HW"
git init -q --bare "$HW/origin.git" 2>/dev/null
git init -q "$HW/work" 2>/dev/null
git -C "$HW/work" remote add origin "$HW/origin.git" 2>/dev/null
PW_EMPTY_TREE=4b825dc642cb6eb9a060e54bf8d69288fbee4904
mk_wip() { # mk_wip <refname>
  local sha
  sha="$(git -C "$HW/work" -c user.name=pw -c user.email=pw@localhost commit-tree "$PW_EMPTY_TREE" -m "wip: fixture $1" 2>/dev/null)"
  [ -n "$sha" ] || { echo "fixture: cannot build a wip commit"; return 1; }
  git -C "$HW/work" push -q origin "$sha:refs/wip/$1" 2>/dev/null
}
mk_wip "issue-4242-first-attempt" && mk_wip "fix-4243-other-work" && mk_wip "ai-fork-headroom"
ck $? "§H fixture: the fixture remote carries refs/wip/* (3 real refs, one with no issue number at all)"
PW_REFS="$(bash "$GATE" --wip-refs 4242 "$HW/work" 2>/dev/null)"
grep -q 'refs/wip/issue-4242-first-attempt' <<<"$PW_REFS"; ck $? "(H1) --wip-refs FINDS the ref for its issue (the verb claim-reaper.sh and claims.sh consume)"
grep -q 'refs/wip/fix-4243-other-work' <<<"$PW_REFS"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H2) …and does NOT match a ref belonging to another issue (the matcher discriminates, it is not a firehose)"
grep -q 'refs/wip/ai-fork-headroom' <<<"$(bash "$GATE" --wip-refs 4243 "$HW/work" 2>/dev/null)"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H3) …and a ref with no issue token in it matches NO issue — which is why bg-rescue-wip.sh now says so out loud"
[ -z "$(bash "$GATE" --wip-refs 99999 "$HW/work" 2>/dev/null)" ]; ck $? "(H4) an issue with no ref answers EMPTY and exits 0 (empty is an answer; unreadable is 2)"
bash "$GATE" --wip-refs 99999 "$TMP/no-such-repo" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ]; ck $? "(H5) …and an EXPLICIT repository that is not one is 2 (UNMEASURED) — no silent fallback to another tree (got $rc)"

# ── the shape: five labelled facts, and the absent block is REFUSED.
sed '/^## PREVIOUS WORK/,$d' "$CANON" > "$TMP/no-pw.txt"
grep -q '^CONTRADICTION TEST:' "$TMP/no-pw.txt"; ck $? "§H fixture: the no-PW brief is otherwise COMPLETE (research + contradiction test intact)"
bash "$GATE" --missing "$TMP/no-pw.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-SECTION'; ck $? "(H6) a brief with NO PREVIOUS WORK section names the block as missing"
bash "$GATE" --check "$TMP/no-pw.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H7) …and is REFUSED with 80, not admitted (got $rc)"
sed '/^PRIOR:/d' "$CANON" > "$TMP/pw-no-prior.txt"
bash "$GATE" --missing "$TMP/pw-no-prior.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-PRIOR'; ck $? "(H8) a block missing ONE label names that label (PRIOR), not the whole block"
bash "$GATE" --check "$TMP/pw-no-prior.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H9) …and is refused (got $rc)"
# ⛔ EVERY FIXTURE BELOW IS DERIVED WITH `sed … "$CANON"` — the FILE — not with a pipe from the
# variable. `printf '%s\n' "$CANON" | sed …` prints the PATH, so the fixture becomes a one-line file
# holding a filename, and every arm below would then be asserting "a brief with no research section"
# while claiming to test the WIP line — the vacuous-fixture failure this suite exists to catch.
sed 's/^WIP:.*/WIP:       none, nothing to see/' "$CANON" > "$TMP/pw-unkeyed.txt"
grep -qx 'WIP:       none, nothing to see' "$TMP/pw-unkeyed.txt"; ck $? "§H fixture: the unkeyed brief really carries the unkeyed WIP line"
bash "$GATE" --missing "$TMP/pw-unkeyed.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-WIP'; ck $? "(H10) an UNKEYED WIP value ('none, nothing to see') is refused — it names no issue to check"

# ── the CONTRADICTION: a keyed absence claim against a ref that exists.
sed 's|^WIP:.*|WIP:       issue-4242 -> none (measured: git ls-remote refs/wip/* at 2026-11-06T00:00Z)|' "$CANON" > "$TMP/pw-contradicted.txt"
grep -qF 'refs/wip/*' "$TMP/pw-contradicted.txt"; ck $? "§H fixture: the absence claim carries a MEASUREMENT NOTE naming refs/wip/* — a note must not be mistaken for a named ref"
bash "$GATE" --check "$TMP/pw-contradicted.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H11) a brief claiming 'no WIP for issue 4242' while refs/wip holds one is REFUSED (got $rc)"
PW_OUT="$(bash "$GATE" --check "$TMP/pw-contradicted.txt" lane 0 "$HW/work" 2>&1)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$PW_OUT"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H12) …the refusal does not print the raw token at the author (it is translated)"
grep -q 'refs/wip/issue-4242-first-attempt' <<<"$PW_OUT"; ck $? "(H13) …it NAMES the ref that contradicts the claim (a refusal that names nothing sends the author to grep)"
grep -q 'CONTINUE that work' <<<"$PW_OUT"; ck $? "(H14) …and says what to do about it, which is the whole point of the handover"
# …and the SAME brief passes on stdin: two passes read the brief, so a second `-` reader at EOF would
# silently see no WIP line and the cross-check would be INERT on pane orders (the inline carrier).
bash "$GATE" --check - lane 0 "$HW/work" < "$TMP/pw-contradicted.txt" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H15) the same contradiction is caught through STDIN (both passes read one materialised body) (got $rc)"
# …and naming ANY ref satisfies the shape: the gate checks the CONTRADICTION, not whether the ref is
# the right one — that judgement is the next actor's, and pretending otherwise would manufacture it.
sed 's|^WIP:.*|WIP:       issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-named.txt"
bash "$GATE" --check "$TMP/pw-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H16) a brief that NAMES the rescued ref is ADMITTED — the block is a handover, not a wall (got $rc)"
# ── the STATED RESIDUAL, ASSERTED SO IT CANNOT BE MISTAKEN FOR A PASS: an unmeasurable refs/wip ADMITS
# the brief and says so. The alternative — refusing every dispatch on a network blip — converts a
# memory gap into a fleet-wide outage, and the claim pre-flight already hard-depends on origin.
# ⛔ THE FIXTURE MUST FAIL THE MEASUREMENT. A repo with a reachable `origin` and no `refs/wip/*` is a
# SUCCESSFUL read that answers "none" (rc 0) — the ordinary case, not the residual. Only a repository
# whose `ls-remote` cannot answer (no `origin` at all, or an unreachable one) exercises this arm.
git init -q "$HW/noremote" 2>/dev/null
PW_OUT="$(bash "$GATE" --check "$TMP/pw-contradicted.txt" lane 0 "$HW/noremote" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H17) an UNREADABLE refs/wip ADMITS the brief (documented residual) (got $rc)"
grep -q 'UNVERIFIED' <<<"$PW_OUT"; ck $? "(H18) …and says the absence claim is UNVERIFIED on stderr, so the pass is never silent"
# ── QUOTED MATERIAL IS NOT A CLAIM (fresh-context review of #3484, P1) ──────────────────────────
# The first cut's WIP reader took the LAST `WIP:` label anywhere in the section with no fence or indent
# awareness, so pasting the canonical block as a REFERENCE both satisfied the shape and switched the
# cross-check off: `issue-<N> -> refs/wip/<ref>` inside a fence read as the author's own claim. Measured
# before the fix: a brief claiming `issue-4242 -> none` was refused (80) alone, and ADMITTED (0) once a
# fenced copy of the block was pasted after it. Two arms, one per carrier of the paste.
{ sed 's|^PRIOR:.*|PRIOR: no previous attempt|' "$TMP/pw-contradicted.txt"
  printf '\nReference (the shape the harness hands you):\n\n```\nWIP:       issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111\n```\n'; } > "$TMP/pw-fenced-after.txt"
grep -q 'issue-4242 -> none' "$TMP/pw-fenced-after.txt"; ck $? "§H fixture: the LIVE claim is still the absence claim (the fenced copy comes after it)"
bash "$GATE" --check "$TMP/pw-fenced-after.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H19) a FENCED quotation of a ref does not switch the cross-check off — the live absence claim is still REFUSED (got $rc)"
{ printf '# a brief\n\n```\n'
  sed -n '/^## PREVIOUS WORK/,/^PRIOR:/p' "$CANON"
  printf '```\n'; } > "$TMP/pw-only-fenced.txt"
bash "$GATE" --missing "$TMP/pw-only-fenced.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-SECTION'; ck $? "(H20) a PREVIOUS WORK block that exists ONLY inside a fence is QUOTED, not claimed — the section is still missing"
# …and the four-column carrier, which is the same quote in CommonMark's other spelling.
awk '{ print "    " $0 }' "$TMP/pw-contradicted.txt" > "$TMP/pw-indented.txt"
bash "$GATE" --missing "$TMP/pw-indented.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-SECTION'; ck $? "(H21) …and an INDENTED copy (a code block) is quoted too, so the whole brief is refused as having no section"
# ── THE DIAGNOSTIC VERB MUST AGREE WITH THE GATE (fresh-context review of #3484, P2). `--missing` is
# what an author iterates with; reading stdin twice made it report "complete, rc=0" for a brief `--check`
# refuses on the SAME bytes.
miss="$(bash "$GATE" --missing - lane 0 "$HW/work" < "$TMP/pw-contradicted.txt" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; ck $? "(H22) --missing on STDIN sees the SAME body --check does (no second EOF reader)"
bash "$GATE" --check - lane 0 "$HW/work" < "$TMP/pw-contradicted.txt" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H23) …and --check on the same bytes refuses it, so (xiv) is not a green over a broken pipe (got $rc)"
# ── CYCLE-2 P1: EVERY `WIP:` VALUE IS CHECKED, NOT THE LAST ONE (fresh-context review of #3484) ──
# The shape check accepted ANY keyed `WIP:` line while the cross-check measured only the LAST one, so
# each carrier below satisfied the shape and made the checker abstain on a line that was never the
# claim. Measured before the fix, all with a live `issue-4242 -> none` against an EXISTING ref:
#   E a pasted canonical block (a live, unfenced `issue-<N> -> refs/wip/<ref>` line — the text this
#     gate itself hands the author), F a trailing `WIP: none`, G a bare `WIP:`, H a keyed line for a
#     DIFFERENT issue, N `pr-<N>` on a lane. Each was ADMITTED (rc=0); each must now be REFUSED.
cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-canon.txt"; sed -n '/^## PREVIOUS WORK/,$p' "$CANON" >> "$TMP/pwplus-canon.txt"
bash "$GATE" --check "$TMP/pwplus-canon.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H24) a pasted canonical block after a live absence claim does NOT switch the check off (got $rc)"
{ cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-none.txt"; printf '\nWIP:       none\n'; } >> "$TMP/pwplus-none.txt" 2>/dev/null || { cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-none.txt"; printf '\nWIP:       none\n' >> "$TMP/pwplus-none.txt"; }
bash "$GATE" --check "$TMP/pwplus-none.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H25) a trailing UNKEYED 'WIP: none' does not exempt the keyed claim above it (got $rc)"
# ⛔ (H25b) ASSERTS THE TOKEN, NOT JUST rc (review of #3621, P2 — VERIFIED by reproduction). rc alone is
# 80 EITHER WAY: with last-wins restored the contradicting-ref token VANISHES while rc stays 80, because
# the trailing unkeyed `none` is refused on its OWN account. So an rc-only arm DESCRIBED this carrier and
# could not fail — a revert of the every-value reader re-opened the fail-open with (H25) still green.
# Measured both ways: shipped token=1, last-wins token=0, rc=80 in both.
miss="$(bash "$GATE" --missing "$TMP/pwplus-none.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; ck $? "(H25b) …and the CONTRADICTED token is what refuses it — rc alone is 80 under last-wins too"
{ cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-bare.txt"; printf '\nWIP:\n' >> "$TMP/pwplus-bare.txt"; }
bash "$GATE" --check "$TMP/pwplus-bare.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H26) a BARE 'WIP:' label does not exempt it either (got $rc)"
{ cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-other.txt"; printf '\nWIP:       issue-4243 -> refs/wip/fix-4243-other @ 111111111111\n' >> "$TMP/pwplus-other.txt"; }
bash "$GATE" --check "$TMP/pwplus-other.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H27) a keyed ref for a DIFFERENT issue does not exempt the claim about this one (got $rc)"
# ⛔ THE ROLE-SCOPING ARM NEEDS A BRIEF THAT IS OTHERWISE CLEAN, or it measures the absence claim it
# inherited instead of the key rule (measured: built from the contradicted fixture it was 80 for the
# FIXER too, for the unrelated reason).
{ cat "$CANON"; printf '\nWIP:       pr-1 -> none\n'; } > "$TMP/pwplus-pr.txt"
bash "$GATE" --check "$TMP/pwplus-pr.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H28) 'pr-<N>' is NOT a lane/worker key — it is the fixer's and the reviewer's (got $rc)"
bash "$GATE" --check "$TMP/pwplus-pr.txt" fixer 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H29) …and for a FIXER it is the right key, so the rule is role-scoped and not a blanket ban (got $rc)"
# ⛔ THE REVIEWER FIXTURE MUST BE THE REVIEWER SECTION (`--section reviewer`): the same file tested as
# `reviewer` is ALSO refused for the missing MUTATION ATTRIBUTION block, which would make this arm
# measure the wrong contract (it did, at 80, until the fixture was role-shaped).
{ bash "$GATE" --section reviewer; printf '\nWIP:       pr-1 -> none\n'; } > "$TMP/pwplus-pr-rev.txt"
bash "$GATE" --check "$TMP/pwplus-pr-rev.txt" reviewer 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H30) …and for a REVIEWER too (it reviews one PR at a head) (got $rc)"
# ── THE INDENT RULE'S BEHAVIOUR, ON A LIVE BRIEF (review cycle 2, P2; corrected in review of #3621).
# ⛔ THESE TWO ARMS ARE CONTROLS, NOT MUTANT-KILLERS: their fixture inherits a LIVE absence claim that
# refuses on its own, so they stay at 80 with the indent logic deleted (measured). They assert the
# RULE's behaviour (an indented late line does not change the verdict); the arms that actually redden
# under `sed 's/^  line = _qskip($0)/  line = $0/'` are H36/H37 below, whose base is a CLEAN claim.
{ cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-ind.txt"; printf '\n    WIP:       issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111\n' >> "$TMP/pwplus-ind.txt"; }
bash "$GATE" --check "$TMP/pwplus-ind.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H31) a 4-COLUMN INDENTED late WIP line is a code block, so the live absence claim still decides (got $rc)"
{ cp "$TMP/pw-contradicted.txt" "$TMP/pwplus-tab.txt"; printf '\n\tWIP:       issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111\n' >> "$TMP/pwplus-tab.txt"; }
bash "$GATE" --check "$TMP/pwplus-tab.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H32) …and the TAB spelling of the same indent (a 4-column stop) too (got $rc)"

# ── CYCLE-3 P1: ONE RECOGNIZER — the shape check called `WIP-:` the `wip` LABEL (`_label` folds
# `[ \t-]+` into a space) while the reader required `^wip[ \t]*:`, so the reader collected NOTHING, the
# cross-check abstained, and a claim of absence went UNCHECKED (measured: rc 0 against an existing ref).
sed 's|^WIP:.*|WIP-:      issue-4242 -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-dashlabel.txt"
grep -q '^WIP-:' "$TMP/pw-dashlabel.txt"; ck $? "§H fixture: the WIP line really carries the dashed label spelling"
bash "$GATE" --check "$TMP/pw-dashlabel.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H33) a DASHED label ('WIP-:') is still the wip label — its absence claim is CHECKED, not skipped (got $rc)"
sed 's|^WIP:.*|WIP --:    issue-4242 -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-dashlabel2.txt"
bash "$GATE" --check "$TMP/pw-dashlabel2.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H34) …and 'WIP --:' too (one recogniser, every separator the label class folds) (got $rc)"
# …and the mirror: an honest NAMED ref under the same spelling is ADMITTED, so the fix is not a blanket
# refusal keyed on the spelling.
sed 's|^WIP:.*|WIP-:      issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-dashlabel-named.txt"
bash "$GATE" --check "$TMP/pw-dashlabel-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H35) …while a NAMED ref under the same spelling is admitted (no false block) (got $rc)"

# ── CYCLE-3 P2: THE QUOTE-SKIP NEEDS A FIXTURE IT CAN ACTUALLY CHANGE. The earlier arms inherited a
# live absence claim that refuses on its own, so they were green with `_qskip` deleted. This one's live
# claim is for an issue with NO ref (admitted), and the ONLY thing that can refuse it is a QUOTED
# `WIP: none` being read as a claim — which is exactly what the indent rule prevents.
sed 's|^WIP:.*|WIP:       issue-99999 -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-clean.txt"
bash "$GATE" --check "$TMP/pw-clean.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "§H control: a clean absence claim for an issue with no ref is ADMITTED (got $rc)"
{ cat "$TMP/pw-clean.txt"; printf '\n    WIP:       none\n'; } > "$TMP/pw-clean-ind.txt"
bash "$GATE" --check "$TMP/pw-clean-ind.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H36) a 4-COLUMN INDENTED 'WIP: none' is a code block and does NOT become a live unkeyed claim — deleting \`_qskip\` reddens THIS arm (got $rc)"
{ cat "$TMP/pw-clean.txt"; printf '\n\tWIP:       none\n'; } > "$TMP/pw-clean-tab.txt"
bash "$GATE" --check "$TMP/pw-clean-tab.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H37) …and the TAB spelling of the same indent (got $rc)"


# ── A GLOB IS NOT A REF (review of #3621, P2) ─────────────────────────────────────────────────────────
# `refs/wip/* is empty` begins with `refs/wip/`, so it was read as "a ref is named" and the check was
# SWITCHED OFF by the most honest possible statement of having looked. Measured rc 0 with a matching
# ref on origin, on the merged baseline too.
sed 's|^WIP:.*|WIP:       issue-4242 -> refs/wip/* is empty (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-glob.txt"
bash "$GATE" --check "$TMP/pw-glob.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H48) a GLOB claim ('refs/wip/* is empty') is a claim of ABSENCE and is CHECKED (got $rc)"
sed 's|^WIP:.*|WIP:       issue-4242 -> refs/wip/ — nothing there (measured)|' "$CANON" > "$TMP/pw-barewip.txt"
bash "$GATE" --check "$TMP/pw-barewip.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H49) …and so is \`refs/wip/\` with no token after it (got $rc)"
bash "$GATE" --check "$TMP/pw-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H50) …while a CONCRETE ref still satisfies it (no over-block; got $rc)"
# ── `keyless — <why>` HAD NO ARM AT ALL (review of #3621, P2): the branch that decides it is a single
# unasserted point whose deletion false-blocks the honest diagnosis-lane form the canonical block hands
# out. Two rows: the form is ADMITTED, and deleting the branch REFUSES it.
sed 's|^WIP:.*|WIP:       keyless — a diagnosis lane with no issue or PR key|' "$CANON" > "$TMP/pw-keyless.txt"
bash "$GATE" --check "$TMP/pw-keyless.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H51) a keyless diagnosis-lane brief is ADMITTED (the third documented form) (got $rc)"
sed 's|^WIP:.*|WIP:       keyless|' "$CANON" > "$TMP/pw-keyless-bare.txt"
bash "$GATE" --check "$TMP/pw-keyless-bare.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H51b) …but a bare 'keyless' with no reason is not (got $rc)"
# ⛔ THE SEPARATOR IS ANY WHITESPACE, NOT JUST A SPACE (cycle 12 review, P2; the citation corrected in
# cycle 13 — this comment first credited "the shape parser" with a test that no longer exists at this
# head). On `origin/main` the only key test WAS the shape parser `_rest ~ /^keyless[ \t]+[^ \t]/`, which
# is whitespace-general; `1519642ff` deleted that test and made the classifier the sole authority, and the
# arm it introduced required a literal SPACE — so the move narrowed a spelling the base accepted. Measured
# on byte-identical briefs: `origin/main` rc 0, the cycle-11 head rc 80 (UNKEYED, a diagnostic about the
# key, for the documented third form). H51c is the row, and it discriminates on its own — it fails against
# the cycle-11 head.
# ⛔ H51d IS THE PARITY ROW, AND ITS CARRIER MATTERS — two findings, in two cycles, and the row is
# only correct because BOTH were applied: the cycle-13 review found this row VACUOUS (its finding 2: the
# space/tab carrier collapses under the trim and re-asserted H51b, so it discriminated nothing and was
# deleted), and the cycle-14 delta review found the remedy wrong (its finding 1, P2: CR, VT and FF
# SURVIVE that trim and do arrive at the arm as whitespace-only). What the row still has to assert: a
# separator followed by WHITESPACE ONLY is refused, so the "reason" must contain a non-whitespace
# character. The carrier has to be a byte the value reader's trailing trim KEEPS — that trim is `[ \t]+`
# (brief-gate.sh:341), so a space/tab-only value collapses to bare `keyless` and re-asserts H51b (the first
# version of this row did exactly that and was vacuous). CR survives the trim and arrives at the arm as
# whitespace-only, so the mutant `[[:space:]]*[![:space:]]*` → `[[:space:]]*` is killed by THIS row
# (`keyless<CR>` 80 → 0) while the bare-`keyless` row alone cannot kill it (80 → 80, measured).
sed "s|^WIP:.*|WIP:       keyless$(printf '\t')— a diagnosis lane with no issue or PR key|" "$CANON" > "$TMP/pw-keyless-tab.txt"
bash "$GATE" --check "$TMP/pw-keyless-tab.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H51c) …and a TAB is a separator too — the base admitted this spelling (got $rc)"
awk -v r="keyless$(printf '\r')" '{ if ($0 ~ /^WIP:/) printf "WIP:       %s\n", r; else print }' "$CANON" > "$TMP/pw-keyless-cr.txt"
bash "$GATE" --check "$TMP/pw-keyless-cr.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H51d) …while a separator + WHITESPACE ONLY is still refused (CR carrier: the trim keeps it) (got $rc)"
MUT_PW4="$TMP/mutant-pw-nokeyless.sh"
sed 's|^      keyless\*)$|      keyless-NEVER*)|' "$GATE" > "$MUT_PW4"
diff -q "$GATE" "$MUT_PW4" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H52) the KEYLESS-BRANCH mutation really changed the file"
bash "$MUT_PW4" --check "$TMP/pw-keyless.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H52b) MUTATION: H51 now FAILS — with the keyless branch deleted the honest form is refused (rc=$rc)"
# ── the KEY is case-folded like the label (review of #3621, nit): `Issue-4242 -> none` was refused.
# ⛔ THE ARM MUST NAME WHICH 80 IT IS (review of #3621, cycle 2, P2). Asserting rc alone was satisfied by
# the UNFIXED gate for a different reason (the key read as unkeyed), so it could not fail. The TOKEN is
# the discriminator, plus the named-ref direction, which the unfixed gate rejects as unkeyed.
sed 's|^WIP:.*|WIP:       Issue-4242 -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-case.txt"
miss="$(bash "$GATE" --missing "$TMP/pw-case.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; ck $? "(H53) a case-folded key ('Issue-4242') is the SAME key — it is looked up, and its contradiction is what refuses it"
sed 's|^WIP:.*|WIP:       Issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-case-named.txt"
bash "$GATE" --check "$TMP/pw-case-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H53b) …so an honest NAMED ref under the folded key is ADMITTED, not refused as unkeyed (got $rc)"
# ── A NUMBER IN BRACKETS IS STILL A NUMBER (review of #3621, cycle 2, P2): `issue-<4242> -> none` was
# keyed-but-UNCHECKED — the doc's "carries a REAL issue number" fail-open, reachable with two brackets —
# and `pr-<1>` bypassed the role rule the same way.
sed 's|^WIP:.*|WIP:       issue-<4242> -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-slotnum.txt"
bash "$GATE" --check "$TMP/pw-slotnum.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H55) 'issue-<4242> -> none' is CHECKED — a bracketed number is still a number (got $rc)"
sed 's|^WIP:.*|WIP:       issue-<4242> -> refs/wip/* is empty (measured)|' "$CANON" > "$TMP/pw-slotglob.txt"
bash "$GATE" --check "$TMP/pw-slotglob.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H55b) …and the bracketed form cannot smuggle a GLOB claim past H48 either (got $rc)"
{ cat "$CANON"; printf '\nWIP:       pr-<1> -> none\n'; } > "$TMP/pw-slotpr.txt"
bash "$GATE" --check "$TMP/pw-slotpr.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H55c) …and 'pr-<1>' does not bypass the role rule on a lane (got $rc)"
# ⛔ THE REFUSAL DIRECTION IS NOT ENOUGH (review of #3621, cycle 3, P3): a misfix that treated the
# bracketed number as UNKEYED would keep H55/H55b/H55c green while falsely refusing the honest form.
# These are the mirror rows, including the BRACKET NAMED-REF path that the optional arrow protects.
sed 's|^WIP:.*|WIP:       issue-<4242> -> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-slot-named.txt"
bash "$GATE" --check "$TMP/pw-slot-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H55d) a bracketed key with a NAMED ref is ADMITTED (got $rc)"
# ⛔ THE FIXTURE MUST BE ROLE-SHAPED: testing the LANE section as `reviewer` is ALSO refused for the
# missing MUTATION ATTRIBUTION block, which would measure the wrong contract (it did, at 80).
for r in fixer reviewer; do
  { bash "$GATE" --section "$r"; printf '\nWIP:       pr-<1> -> none\n'; } > "$TMP/pw-slotpr-$r.txt"
  bash "$GATE" --check "$TMP/pw-slotpr-$r.txt" "$r" 0 "$HW/work" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ]; ck $? "(H55e[$r]) …while 'pr-<1>' IS the right key for a $r (the role rule, not a blanket ban) (got $rc)"
done
# ── ANY SPELLING OF A BRACKETED NUMBER IS STILL A NUMBER (review of #3621, cycle 3, P2): requiring a
# digit immediately after `<` left `issue-<#4242>`, `issue-< 4242>`, `issue-<issue-4242>` UNCHECKED — and
# `issue #4242` is the natural way to write it.
for spell in 'issue-<#4242>' 'issue-< 4242>' 'issue-<issue-4242>' 'issue-<+4242>'; do
  sed "s|^WIP:.*|WIP:       $spell -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|" "$CANON" > "$TMP/pw-spell.txt"
  bash "$GATE" --check "$TMP/pw-spell.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 80 ]; ck $? "(H57['$spell']) a bracketed number in ANY spelling is CHECKED (got $rc)"
done
sed 's|^WIP:.*|WIP:       issue-<#4242> -> refs/wip/* is empty (measured)|' "$CANON" > "$TMP/pw-spellglob.txt"
bash "$GATE" --check "$TMP/pw-spellglob.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H57b) …and it cannot smuggle the GLOB claim past H48 either (got $rc)"
# ⛔ A REFUSAL-ONLY ARM IS NOT ENOUGH FOR A WIDENED SPELLING (review of #3621, cycle 4, P3): a misfix that
# marked `<#…>`/`<+…>` UNKEYED keeps every refusal row green while falsely refusing the honest form. One
# admitted-direction row per spelling kills that mutant.
for spell in 'issue-<#4242>' 'issue-< 4242>' 'issue-<issue-4242>' 'issue-<+4242>'; do
  sed "s|^WIP:.*|WIP:       $spell -> refs/wip/issue-4242-first-attempt @ 111111111111|" "$CANON" > "$TMP/pw-spell-named.txt"
  bash "$GATE" --check "$TMP/pw-spell-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ]; ck $? "(H57c['$spell']) …and the honest NAMED form under that spelling is ADMITTED (no false block) (got $rc)"
done
# ── THE FIRST DIGIT RUN, NOT EVERY DIGIT (review of #3621, cycle 4, P1). Concatenating the runs measured
# a key that does not exist (`42421234`) and ADMITTED the claim it should refuse.
for v in 'issue-<#4242 (prev attempt #1234)>' 'issue-<4242, 5555>' 'issue-<4242 attempt 2>'; do
  sed "s|^WIP:.*|WIP:       $v -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|" "$CANON" > "$TMP/pw-firstrun.txt"
  miss="$(bash "$GATE" --missing "$TMP/pw-firstrun.txt" lane 0 "$HW/work" 2>/dev/null)"
  grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; rc=$?
  [ "$rc" -eq 0 ]; ck $? "(H59['$v']) the FIRST digit run is the key — a second number in the bracket does not move it (token asserted, not just rc)"
done
# ── AN UNTERMINATED BRACKET IS STILL KEYED AND STILL CHECKED (review of #3621, cycle 4, P2): dropping the
# closing `>` used to fall through to the unfilled-slot arm and go UNCHECKED.
# ⛔ AND THE ARM MUST NAME WHICH 80 IT IS (review of #3621, cycle 5, P3): rc alone cannot tell "checked and
# contradicted" from "never checked" — deleting the whole arm still yields 80 through the unkeyed branch.
# The token is the discriminator.
sed 's|^WIP:.*|WIP:       issue-<4242 - none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-unterm.txt"
miss="$(bash "$GATE" --missing "$TMP/pw-unterm.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; ck $? "(H60) an UNTERMINATED bracket ('issue-<4242 - none') is still KEYED and MEASURED (the token proves the lookup, rc alone would not)"
grep -qx 'PREVIOUS-WORK-WIP' <<<"$miss"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H60b) …and it is not refused as merely UNKEYED — the number was read, not discarded"
# ⛔ THE SLOT SENTINEL IS NOT A PREFIX (review of #3621, cycle 5, P3): `issue-slot*` matched `issue-slot4242`,
# an author-spellable route to the unchecked arm WITH a number in it. Both of these measured rc 0 there.
# ⛔ A BRACKET WITH NO DIGITS IS THE SLOT (documented), so the escapes tested here are the ones that DO
# carry a number in the key part: a prefix collision, and a number glued after the closing bracket.
for v in 'issue-slot4242' 'issue-<4242>4242>' 'issue-<x4242>'; do
  sed "s|^WIP:.*|WIP:       $v -> none (measured: git ls-remote refs/wip/* at 2026-11-06)|" "$CANON" > "$TMP/pw-slotescape.txt"
  bash "$GATE" --check "$TMP/pw-slotescape.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 80 ]; ck $? "(H61['$v']) a slot-LOOKING spelling carrying a number cannot reach the unchecked arm (got $rc)"
done
# ── `WIP_:` IS NOT A `wip` LABEL TO THE SHAPE PARSER (`_label` folds only space/hyphen), and the reader
# no longer collects it either: ONE verdict, fail-closed, from both readers. The READER half is only
# observable in the TOKEN set, so this is an absence fixture and the assertion is on the tokens — `rc`
# alone cannot tell the two worlds apart (the shape parser refuses either way).
sed 's|^WIP:.*|WIP_:      issue-4242 -> none (measured)|' "$CANON" > "$TMP/pw-under-absence.txt"
miss="$(bash "$GATE" --missing "$TMP/pw-under-absence.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -qx 'PREVIOUS-WORK-WIP' <<<"$miss"; ck $? "(H58) 'WIP_:' is not a wip label — the brief is refused for having no WIP line"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H58b) …and the reader did NOT collect it either — no CONTRADICTED token, so the two readers agree (a reader that collected it would add one)"
sed 's|^WIP:.*|WIP_:      issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-under.txt"
bash "$GATE" --check "$TMP/pw-under.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H58c) …so the named form is refused too, and for the same reason (got $rc)"
# ── `WIP<TAB>:` IS A NORMALISED DELIMITER NOW, AND THE ARM IS A **PARITY** TEST (#4350 row `H63*`).
# ⛔ WHAT CHANGED AND WHY, STATED SO THE DELETION IS VISIBLE. The three original arms asserted that a
# TAB before the colon matched NO label, on the argument that the reader's `[ -]*` could not span a TAB
# either — so shape and reader agreed by both being BLIND. #4350 accepts `<TAB>:` as one of the seven
# delimiters (`delim-tab-colon`) precisely because it is a delimiter an author types and the intent is
# legible. That makes the OLD assertions wrong on purpose, but it does NOT relax the property they
# existed for: the cross-check must still BITE on the spelling. So the guarantee is preserved in the
# only form that is still meaningful — the SAME claim, in the newly-accepted spelling, must be
# MEASURED (absence contradicted against a live ref) and its named form ADMITTED. A reader that went
# blind while the shape accepted the line would satisfy the shape and skip the check: the #3484
# fail-open, and that is what these arms now refuse.
tab="$(printf '\t')"
sed "s|^WIP:.*|WIP${tab}:      issue-4242 -> none (measured)|" "$CANON" > "$TMP/pw-tab-absence.txt"
miss="$(bash "$GATE" --missing "$TMP/pw-tab-absence.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; ck $? "(H63) 'WIP<TAB>:' is a normalised delimiter — and the cross-check BITES on it (the absence claim is contradicted against the live ref, so the two readers still agree)"
bash "$GATE" --check "$TMP/pw-tab-absence.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H63b) …and --check refuses that contradiction at 80 (got $rc)"
sed "s|^WIP:.*|WIP${tab}:      issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111|" "$CANON" > "$TMP/pw-tab-named.txt"
bash "$GATE" --check "$TMP/pw-tab-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H63c) …while the NAMED form at the SAME spelling is ADMITTED, so the delimiter is normalised rather than banned (got $rc)"
sed 's|^WIP:.*|WIP:      issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-colon-named.txt"
bash "$GATE" --check "$TMP/pw-colon-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H63d) CONTROL: the colon spelling of the same named form is ADMITTED too — so (H63c) is about the delimiter, not about the ref (got $rc)"

# ── `(H54/H54b/H54c)` ARE **RETIRED, NOT WEAKENED** (#4350). They byte-compared TWO copies of
# `_qskip` and `_fence` — one in `BRIEF_GATE_AWK`, one in `BRIEF_GATE_WIP_AWK` — and they passed for
# years while that duplication WAS the defect: two recognizers for one question produced the `#3484`
# cycle-3 and `#3621` cycles 2-3 fail-opens, each of the shape "the shape parser saw a `wip` label and
# the reader did not". #4350 deletes the second copy, so there is nothing left to compare and keeping
# the arm would demand the duplication back. The property those arms existed for is now STRUCTURAL
# (one program, one `_qskip`, one `_fence`, one `_flush`, and the shape flag is set in the same branch
# as the value list), and it is asserted in that form below — a form that cannot pass by finding two
# equal copies.
for fn in _qskip _fence _label _extract_keys; do
  n="$(grep -c "^function $fn(" "$GATE")"
  [ "$n" = "1" ]; ck $? "(H54) $fn is defined exactly ONCE across the whole validator — one recognizer, so the #3484/#3621 two-copy divergence has no second copy to drift from (found $n)"
done
grep -q '^BRIEF_GATE_WIP_AWK=' "$GATE"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H54d) …and BRIEF_GATE_WIP_AWK is GONE, so a future author cannot quietly reintroduce the second reader"
grep -q '_wv\[++_wn\] = v' "$GATE"; ck $? "(H54e) …and the `WIP:` value collector really lives in the one parser (the anchor §H's last-wins mutant targets)"
# ── `--missing` MUST NOT ANSWER CANNOT-VERIFY WITH STATUS 0 (review of #3621, cycle 2, P3): with an
# unusable TMPDIR it printed GATE-UNAVAILABLE and returned 0, so a consumer's `if ! --missing` read a
# cannot-verify as SUCCESS. `--check` already answered 78 for the same condition.
out="$(TMPDIR=/nonexistent-brief-gate-$$ bash "$GATE" --missing - lane 0 "$HW/work" < "$TMP/pw-clean.txt" 2>/dev/null)"; rc=$?
grep -q 'GATE-UNAVAILABLE' <<<"$out"; ck $? "(H56) an unusable TMPDIR answers GATE-UNAVAILABLE from --missing"
[ "$rc" -eq 78 ]; ck $? "(H56b) …with status 78 (cannot verify), never 0 (got $rc)"

# ── THE ARROW IS NOT REQUIRED FOR A BRACKET KEY (review of #3621, cycle 8, P2): `issue-<4242>
# refs/wip/issue-4242-first-attempt` (no arrow) was refused with "read the ref you already named",
# because the claim was derived from the text after the ARROW and there was none. The claim now follows
# the BRACKET CLOSE, so both spellings agree.
sed 's|^WIP:.*|WIP:       issue-<4242> refs/wip/issue-4242-first-attempt @ 111111111111|' "$CANON" > "$TMP/pw-noarrow-named.txt"
bash "$GATE" --check "$TMP/pw-noarrow-named.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H62) a bracket key with NO ARROW that NAMES its ref is ADMITTED — the claim follows the bracket, not the arrow (got $rc)"
sed 's|^WIP:.*|WIP:       issue-<4242> none (measured: git ls-remote refs/wip/* at 2026-11-06)|' "$CANON" > "$TMP/pw-noarrow-none.txt"
miss="$(bash "$GATE" --missing "$TMP/pw-noarrow-none.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss"; ck $? "(H62b) …while the same shape claiming ABSENCE is measured and contradicted (the mirror, so H62 is not a free pass)"

# ── NON-VACUITY: remove the check and the arms above go green.
MUT_PW="$TMP/mutant-pw.sh"
# ⛔ THE ANCHOR TRACKS THE CALL SITE (review cycle 2): the reader now takes the ROLE too, and an anchor
# that stops matching makes the "mutant" byte-identical to the real file — the arm that proves the check
# is load-bearing then passes for the wrong reason. The diff assertion below is what catches that.
# ⛔ IT WAS RE-POINTED FOR #4152, AND THAT IS THE MECHANISM WORKING: the call site now passes the FOLDED
# role (`$grade`) instead of `$role`, so the old anchor stopped matching and (H38) reddened ON the change
# instead of silently grading a mutant that no longer existed. Any future edit here moves this with it.
# ⛔ RE-POINTED FOR #4350, AND THAT IS THE MECHANISM WORKING AGAIN: the cross-check no longer calls
# `brief_gate_previous_work` (which re-parsed the brief); it consumes the `W`/`C` records the ONE parser
# already produced, via `brief_gate_eval_wip`. The old anchor stopped matching, so it is moved to the
# call site that really performs the check — a stale anchor here would grade a byte-identical "mutant".
sed 's|^    pw="\$(brief_gate_eval_wip "\$repo" "\$grade" "\$wrecs" "\$crecs")"$|    pw=""  # MUTANT: no cross-check|' "$GATE" > "$MUT_PW"
diff -q "$GATE" "$MUT_PW" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H38) the cross-check mutation REALLY changed the file (its anchor still matches)"
bash -n "$MUT_PW"; ck $? "(H39) …and the mutant still parses"
bash "$MUT_PW" --check "$TMP/pw-contradicted.txt" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H40) MUTATION: (v) now FAILS — with the cross-check removed the contradicted brief is admitted (rc=$rc)"
bash "$MUT_PW" --check "$TMP/no-pw.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(H41) …and the SHAPE refusal is untouched by that mutant, so (ii) was not green because of it (rc=$rc)"
# ⛔ THE EVERY-VALUE READER NEEDS ITS OWN MUTANT (review cycle 3, P2). `pw=""` deletes the whole check,
# which proves nothing about WHICH values are read. This revert restores "the last WIP line wins" — the
# exact shape cycle 2 found — and the carriers that must notice are named one by one.
MUT_PW3="$TMP/mutant-pw-lastwins.sh"
# ⛔ TWO ANCHORS, BOTH PROVEN (review of #3621, P2). The second `sed` expression below spells the source
# `\n` as `\n`, which GNU sed reads as a NEWLINE \u2014 the pattern then matched nothing, so the "last-wins"
# mutant left the every-value printer in place, `_n` was never incremented, the reader emitted NOTHING,
# and H42 was green over a mutant that deletes the reader rather than one that restores last-wins. The
# two anchors are now asserted SEPARATELY, by grepping the mutant for the text each one writes.
# ⛔ THE PRINTER ANCHOR IS MATCHED ON ITS STABLE PREFIX, not on the `\t`/`\n` literals: spelling those in
# a sed PATTERN is where the first attempt went inert (a BRE `\n` is a newline, so the pattern matched
# nothing and the mutant silently kept the every-value loop). `.` for the escapes, and the replacement
# writes the two characters back with `\\t`.
# ⛔ BOTH ANCHORS RE-POINTED AT THE ONE PARSER (#4350): the collector is `_wv[++_wn] = cur_val` inside
# `_flush()`, and the PRINTER is the `all`-mode `_i` loop — NOT the `wip`-mode `_j` loop, which the
# back-compat wrapper uses. Targeting `_i` is what keeps this mutant a LAST-WINS mutant rather than an
# inert expression that leaves the every-value loop standing.
sed -e 's|^    _wv\[++_wn\] = v$|    val = v|' \
    -e 's|^  for (_i = 1;.*$|  if (length(val) > 0) printf "W\\t\\t%s\\n", val|' \
    "$GATE" > "$MUT_PW3"
grep -qx '    val = v' "$MUT_PW3"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H42) the LAST-WINS mutation replaced the COLLECTOR anchor (the file really changed there)"
grep -q 'if (length(val) > 0) printf "W' "$MUT_PW3"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(H42a) …and the PRINTER anchor too — an inert expression leaves the every-value loop in place and the mutant then proves nothing"
grep -q '_wv\[++_wn\] = v' "$MUT_PW3"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H42b) …and the old collector is GONE (a mutant that kept it would not be last-wins either)"
bash -n "$MUT_PW3"; ck $? "(H43) …and it still parses"
# ⛔ NOT EVERY CARRIER FLIPS UNDER THIS MUTANT, and asserting one that cannot would be its own
# vacuous arm — so each carrier is named by what it ACTUALLY does, MEASURED. (Review of #3621, P2: the
# first version of this comment mis-cited both arms it named — (H5) is the `--wip-refs` explicit-repo
# arm and has NO `WIP:` line at all (:868), and (H16) is the named-ref arm, which is ADMITTED with a
# single `WIP:` line and therefore has no trailing line — while (H25), the carrier it described, was not
# named at all.)
# ⛔ FLIP — the mutant ADMITS them, so `rc -eq 0` below is the claim: (H24) a pasted canonical block,
# (H27) a keyed line for another issue, and (H26) a BARE `WIP:`, whose last value is EMPTY, so last-wins
# collects nothing and the key check has nothing to refuse.
# ⛔ DO NOT FLIP ON rc — (H25) a trailing UNKEYED `WIP: none`. Last-wins collects the value `none` off an
# unkeyed line, which is refused on its OWN account, so rc stays 80 while the contradicting-ref token
# DISAPPEARS. Its discriminator is therefore the TOKEN, asserted by (H25b) and by (H44b) below; an
# rc-only assertion cannot fail here and is exactly the non-discriminating shape this suite forbids.
for pair in "pwplus-canon.txt:H24" "pwplus-other.txt:H27" "pwplus-bare.txt:H26"; do
  f="${pair%%:*}"; lab="${pair#*:}"
  bash "$MUT_PW3" --check "$TMP/$f" lane 0 "$HW/work" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ]; ck $? "(H44) MUTATION: ${lab} now FAILS — with last-wins restored that brief is ADMITTED (rc=$rc)"
done
# (H44b) THE TOKEN-GONE HALF: for the carrier that does NOT flip rc, the token IS the discriminator —
# under last-wins the contradicted ref is never inspected, so it vanishes. This is what makes (H25b)
# non-vacuous WITHOUT relying on rc, which cannot move here.
miss3="$(bash "$MUT_PW3" --missing "$TMP/pwplus-none.txt" lane 0 "$HW/work" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$miss3"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H44b) MUTATION: (H25b) now FAILS — with last-wins restored the contradicting-ref token is GONE (rc stays 80, so only the token can catch this)"
MUT_PW2="$TMP/mutant-pw2.sh"
sed 's|^  if (!pwsec) print "PREVIOUS-WORK-SECTION"$|  # MUTANT: no section token|' "$GATE" > "$MUT_PW2"
diff -q "$GATE" "$MUT_PW2" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H45) the section-token mutation really changed the file"
# ⛔ THIS MUTANT REMOVES ONE TOKEN, AND THE ARM SAYS EXACTLY THAT. The five LABEL tokens still refuse a
# brief with no block at all, so asserting "the brief is admitted" would be false; asserting the token
# is gone is the claim §H(ii) actually rests on.
bash "$MUT_PW2" --missing "$TMP/no-pw.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-SECTION'; rc=$?
[ "$rc" -ne 0 ]; ck $? "(H46) MUTATION: (ii) now FAILS — with the token line deleted, no-PW is no longer named as PREVIOUS-WORK-SECTION"
bash "$MUT_PW2" --missing "$TMP/no-pw.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-CLAIM'; ck $? "(H47) …and the FIVE LABEL tokens still refuse the same brief, so (x-b) removed a token and not the contract"

echo
echo "§J (#4152) the CHEAP CHECK and the DISPATCH PATH are ONE VERDICT — same code, same list, ONE pass"
# ── WHY THIS SECTION EXISTS. `--check` is the cheap pre-flight an author runs before dispatching, and
# `nonblocking-dispatch.sh` is the path that then judges the same bytes. MEASURED 2026-11-18: the cheap
# check returned 0 on a brief the dispatcher refused; with that fixed, the dispatcher refused AGAIN for
# a rule the first refusal had never mentioned — three attempts to start one lane. So every arm below is
# BEHAVIOURAL and COMPARATIVE: the tokens and the two callers' own output, compared against each other
# rather than against a hand-typed expectation that could drift with the contract.
#
# ⛔ THE FIXTURE IS §H's `no-pw.txt` ON PURPOSE — CANONICAL minus the `## PREVIOUS WORK` section, i.e.
# complete in every other respect, so the only thing it can be refused for is the two PREVIOUS WORK
# requirements: the block, and the KEY SHAPE of the `WIP:` line the block must contain.
NB="$HERE/nonblocking-dispatch.sh"
[ -x "$NB" ] || [ -f "$NB" ]; ck $? "§J fixture: the dispatch path under test is the SHIPPED nonblocking-dispatch.sh"
grep -q '^## RESEARCH FIRST' "$TMP/no-pw.txt"; ck $? "§J fixture: the no-PW brief still carries its research contract (so the arms below are about PREVIOUS WORK)"
agree_tokens() { # agree_tokens <gate> <brief> [role] [round] [repo] — a SET comparison: token ORDER
  local g="$1" f="$2"; shift 2                        # must never be able to make two verdicts look
  bash "$g" --missing "$f" "$@" 2>/dev/null | sort | tr '\n' ' '   # different, or to hide a divergence.
}
miss_nopw="$(bash "$GATE" --missing "$TMP/no-pw.txt" 2>/dev/null)"
grep -qx 'PREVIOUS-WORK-SECTION' <<<"$miss_nopw"; ck $? "(J1) ONE PASS: a brief with NO PREVIOUS WORK block names the BLOCK — the requirement the first attempt is refused for"
grep -qx 'PREVIOUS-WORK-WIP' <<<"$miss_nopw"; ck $? "(J2) …AND the KEY SHAPE of the WIP line in the SAME response — the author cannot discover a rule that the block's own refusal does not state, which is the SECOND refusal #4152 measured"
bash "$GATE" --check "$TMP/no-pw.txt" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J3) …and the DOCUMENTED cheap form — \`--check <file>\`, role omitted — REFUSES it (rc=$rc)"
J_OUT="$(bash "$GATE" --check "$TMP/no-pw.txt" 2>&1)"
grep -q 'containing CLAIM:, WIP:, BRANCH:, WORKTREE: and PRIOR:' <<<"$J_OUT"; ck $? "(J4) …and the refusal LIST teaches the block"
# ⛔ BEHAVIOURAL, NOT A WORDING PIN (#4350). The literal `START the value with the key` was a
# SPELLING assertion: it pinned one phrasing of the teaching, so the fix that REWORDED the WIP bullet
# (to describe the embedded/inferred key forms) reddened an arm whose claim — "the key requirement is
# taught in the SAME refusal as the block" — was still true. What is asserted is now the pair of facts
# the author needs: the requirement is about the KEY, and the canonical form is shown.
grep -q 'include the key' <<<"$J_OUT"; ck $? "(J5) …AND the key shape, in that SAME list (the requirement is stated as a requirement on the KEY) — both fixes are visible in one pass, not one layer per attempt"
grep -q 'issue-<N> -> refs/wip/<ref>' <<<"$J_OUT"; ck $? "(J5b) …and the canonical pasteable form of the WIP line is right there in the same list"
# ── THE AGREEMENT, axis 1: the ROLE. `worker` is the dispatcher's role; `lane` is what an author's
# `--check <file>` gets by default. One contract, so one verdict — see `brief_gate_grade_role`.
agree_lane="$(agree_tokens "$GATE" "$TMP/no-pw.txt" lane)"
agree_worker="$(agree_tokens "$GATE" "$TMP/no-pw.txt" worker)"
[ "$agree_lane" = "$agree_worker" ]; ck $? "(J6) the AUTHOR's default role (lane) and the DISPATCHER's role (worker) are ONE contract — identical token list [${agree_lane}]"
bash "$GATE" --check "$TMP/no-pw.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J7) …and both roles refuse (lane rc=$rc), so the equality above is not an equality of two ADMITTANCES"
bash "$GATE" --check "$TMP/no-pw.txt" worker >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J8) …(worker rc=$rc)"
# ── THE AGREEMENT, axis 2: THE DISPATCH PATH ITSELF, driven. The acceptance criterion is "the same
# message and the same list", so the two callers' output is compared BY BYTES.
mkdir -p "$TMP/agree-o" "$TMP/agree-wt"
# ⛔ THE WORKTREE IS A REAL GIT REPO WITH AN ORIGIN, even though NEITHER fixture below carries a KEYED
# `issue-<N>` claim for the cross-check to look up (so no `ls-remote` is reached and the arms cost no
# network). It is faithful to what the dispatcher requires of `$WT` — `run_agent`'s LAND-BACKLOG gate
# derives the slug from `$WT`'s origin and refuses a bare `mkdir` — so if the refusal ever moved later
# in the file, this arm would still be measuring the BRIEF and not a missing remote.
git -C "$TMP/agree-wt" init -q 2>/dev/null || true
git -C "$TMP/agree-wt" remote add origin https://github.com/owner/repo.git 2>/dev/null || true
# ⛔ THE GATE'S BODY, NOT THE WHOLE STDERR: the dispatcher prints one naming line of its OWN before the
# gate's output (its resolver's path, #2708). Everything from the gate's first line on is the
# validator's, and that is what must match. (awk reads all input, so no early exit and no SIGPIPE.)
agree_body() { awk '/^\[brief-gate\] REFUSED/{f=1} f'; }
AGREE_NOPW="$TMP/agree-no-pw.txt"; cp "$TMP/no-pw.txt" "$AGREE_NOPW"   # one brief, one arm
J_OUT2="$( env -u O_WORK O="$TMP/agree-o" bash "$NB" agreeno "$TMP/agree-wt" "$AGREE_NOPW" 5 2>&1 )"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J9) the DISPATCH PATH refuses the SAME brief with 80 (rc=$rc)"
printf '%s\n' "$J_OUT2" | agree_body > "$TMP/agree-d.txt"
bash "$GATE" --check "$AGREE_NOPW" worker 0 "$TMP/agree-wt" > "$TMP/agree-c.txt" 2>&1
diff -q "$TMP/agree-d.txt" "$TMP/agree-c.txt" >/dev/null; ck $? "(J10) …with BYTE-IDENTICAL output to \`--check <brief> worker 0 <repo>\` — the exit code MEANS the same thing in both places, so a green cheap run is evidence about the dispatch"
grep -q 'include the key' <<<"$J_OUT2"; ck $? "(J11) …and the DISPATCHER's own list teaches the WIP key shape too (J2 is not a token only the diagnostic verb prints)"
bash "$GATE" --missing "$AGREE_NOPW" worker 0 "$TMP/agree-wt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-WIP'; ck $? "(J12) …because the RANKED token list behind that body carries it (the repo argument changes nothing about this refusal, and the arm proves it rather than assuming it)"
# ── THE ALIAS DID NOT ERASE A REAL ROLE DIFFERENCE. A `pr-<N>` WIP key belongs to a FIXER, and `fixer`
# is a role the CALLER must name — if the fold had collapsed every role, this pair would agree and a
# fixer's brief would silently be judged as a lane's (the mirror of #4152's defect).
AGREE_PR="$TMP/agree-prkey.txt"
sed 's|^WIP:.*|WIP:       pr-4242 -> none (measured: git ls-remote refs/wip/* at 2026-11-19T00:00Z)|' "$CANON" > "$AGREE_PR"
grep -q 'pr-4242 -> none' "$AGREE_PR"; ck $? "§J fixture: the role-sensitive brief really carries a fixer PR key"
bash "$GATE" --check "$AGREE_PR" fixer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(J13) …which a FIXER's brief may use (admitted, rc=$rc) — the genuine role difference survives the fold"
bash "$GATE" --check "$AGREE_PR" worker >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J14) …and which the DISPATCHER's role refuses (rc=$rc), so a fixer brief graded as the dispatcher's role cannot pass"
J_OUT3="$( env -u O_WORK O="$TMP/agree-o" bash "$NB" agreepr "$TMP/agree-wt" "$AGREE_PR" 5 2>&1 )"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J15) the dispatcher refuses the role-sensitive brief too (rc=$rc)"
printf '%s\n' "$J_OUT3" | agree_body > "$TMP/agree-d2.txt"
bash "$GATE" --check "$AGREE_PR" worker 0 "$TMP/agree-wt" > "$TMP/agree-c2.txt" 2>&1
diff -q "$TMP/agree-d2.txt" "$TMP/agree-c2.txt" >/dev/null; ck $? "(J16) …byte-identically to the cheap check at the SAME role/round/repo"
# ── NON-VACUITY. Each new assertion is MUTATED below, and each mutation is proven to (a) really change
# the program and (b) make its own arm FAIL. A shared helper (`agree_tokens`) is used for the mutant, so
# the mutant is graded by exactly the code (J6) is graded by.
MUT_ONEPASS="$TMP/mutant-onepass.sh"
sed 's|^  if (!pwsec) print "PREVIOUS-WORK-WIP"$|  # MUTANT: one pass removed|' "$GATE" > "$MUT_ONEPASS"
bash "$MUT_ONEPASS" --missing "$TMP/no-pw.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-WIP'; rc=$?
[ "$rc" -ne 0 ]; ck $? "(J20) MUTATION: (J2) now FAILS — with the one-pass line gone the key shape is SILENT again, which is exactly the second refusal #4152 measured"
bash "$MUT_ONEPASS" --missing "$TMP/no-pw.txt" 2>/dev/null | grep -qx 'PREVIOUS-WORK-SECTION'; ck $? "(J21) …while the BLOCK token survives that mutant, so (J1) was not green because of the same line"
bash "$MUT_ONEPASS" --check "$TMP/no-pw.txt" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J22) …and the brief is still REFUSED, so the arm removed a REPORTED requirement and not the refusal itself (rc=$rc)"
# ⛔ THE ROLE-DIVERGENCE MUTANT IS A WRAPPER, AND THE SHAPE IS THE HONEST ONE. The agreement is enforced
# by FOLDING the two names, so reverting that fold alone changes nothing TODAY — no rule in the file
# branches on `worker`, and that unreachability is the property under test. What must be shown is that
# (J6) can FAIL if the two names ever became two contracts; so the mutant IS two contracts: the real
# gate, plus a `worker`-only requirement bolted in front of it.
MUT_ROLE="$TMP/mutant-worker-role.sh"
{
  printf '#!/usr/bin/env bash\n'
  printf '# MUTANT: worker is NOT an alias of lane — it carries a contract of its own.\n'
  printf 'if [ "${1:-}" = "--missing" ] && [ "${3:-}" = "worker" ]; then\n'
  printf '  bash %q --missing "${2:--}" lane "${4:-0}" "${5:-}"; printf "WORKER-ONLY\\n"; exit 0\n' "$GATE"
  printf 'fi\n'
  printf 'exec bash %q "$@"\n' "$GATE"
} > "$MUT_ROLE"
mut_lane="$(agree_tokens "$MUT_ROLE" "$TMP/no-pw.txt" lane)"
mut_worker="$(agree_tokens "$MUT_ROLE" "$TMP/no-pw.txt" worker)"
[ "$mut_lane" != "$mut_worker" ]; ck $? "(J25) MUTATION: (J6) now FAILS — with two contracts for one role the author's check and the dispatcher's check disagree again: lane=[${mut_lane}] worker=[${mut_worker}]"
[ "$mut_lane" = "$agree_lane" ]; ck $? "(J26) …and the mutation touched ONLY the worker side (the lane verdict is unchanged), so (J6) was not green because a rule had been deleted"
# ⛔ AND THE DISPATCHER'S OWN CALL IS GRADED, because "the same message" is a claim about THIS CALLER
# and not about the gate. The fixture keeps the shipped dispatcher and forwards the real grader's
# call with only the role changed; `$O/spawn-gate.sh` is an isolated stub so no agent can run. The
# substitute role is `reviewer`, NOT `fixer`: a fixer would ADMIT the role-sensitive brief, and this
# arm is about the refusal text, not about launching an agent. No source-spelling anchor is used.
MUT_NB_DIR="$TMP/agree-mut-nb"; mkdir -p "$MUT_NB_DIR/bg" "$MUT_NB_DIR/state"
{
  printf '. "%s"\n' "$HERE/spawn-gate.sh"
  printf 'run_agent() { echo "INERT_WORKER=1" >> "$2"; return 0; }\n'
} > "$MUT_NB_DIR/spawn-gate.sh"
cat > "$MUT_NB_DIR/brief-gate.sh" <<EOS
#!/usr/bin/env bash
_gate='$GATE'
if [ "\${1:-}" = "--check" ] && [ "\${3:-}" = "worker" ]; then
  bash "\$_gate" "\$1" "\$2" reviewer "\${4:-0}" "\${5:-}"
  exit \$?
fi
bash "\$_gate" "\$@"
EOS
chmod 755 "$MUT_NB_DIR/brief-gate.sh"
J_OUT4="$( env -u O_WORK O="$MUT_NB_DIR" bash "$NB" agreemut "$TMP/agree-wt" "$AGREE_PR" 5 2>&1 )"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J29) the dispatcher fixture still refuses that brief (rc=$rc), so the arm below compares two REFUSALS and not a refusal with an admission"
printf '%s\n' "$J_OUT4" | agree_body > "$TMP/agree-d3.txt"
diff -q "$TMP/agree-d3.txt" "$TMP/agree-c2.txt" >/dev/null; rc=$?
[ "$rc" -ne 0 ] && grep -q 'MUTATION ATTRIBUTION' "$TMP/agree-d3.txt"; ck $? "(J30) MUTATION: (J16) now FAILS — a dispatcher grading a different role no longer produces the cheap check's message, which is the whole claim of (J10)/(J16)"


# ── THE AGREEMENT, axis 3: WHICH REPOSITORY the PREVIOUS WORK cross-check measures. This is the arm
# for the ONE edit in this diff that can change a VERDICT (`nonblocking-dispatch.sh:206` passing `$WT`
# as the fourth positional), and a fresh-context review measured it UNREACHABLE: `brief_gate_previous_
# work` consults the repository argument only AFTER it has parsed an `issue-<N>` key out of a `WIP:`
# value (`[ -n "${issues// /}" ] || return 0` precedes `repo="$(brief_gate_repo "$repo")"`), and BOTH
# §J fixtures above are deliberately KEYLESS. So `$WT` was read by no arm and reverting `0 "$WT"` left
# this whole section green — rule 3 of the non-vacuity contract (`#3442`), and the misleading kind of
# green: it reads as coverage of the repo axis that does not exist.
#
# THE FIXTURE, and why it takes TWO repositories: the axis under test is WHICH repository is measured,
# so one tree cannot distinguish the arms. Two LOCAL BARE repos serve as the origins, so `git ls-remote`
# answers OFFLINE and this stays hermetic (no network, no `gh`). `origin-wip` holds
# `refs/wip/issue-4242-briefgate` — the hyphen-delimited segment `4242` is #3382's declared naming rule —
# and `origin-plain` holds none. `agree-keyed-wt` has the first as its origin and `agree-keyed-cwd` the
# second. The brief is CANONICAL plus a KEYED absence claim, so the cross-check is the ONLY thing that
# can refuse it: every other requirement is satisfied.
AGREE_KEYED="$TMP/agree-keyed.txt"
sed 's|^WIP:.*|WIP:       issue-4242 -> none (measured: git ls-remote refs/wip/* at 2026-11-20T00:00Z)|' "$CANON" > "$AGREE_KEYED"
grep -q '^WIP:.*issue-4242 -> none' "$AGREE_KEYED"; ck $? "§J fixture: the repo-axis brief really carries a KEYED absence claim, so the cross-check has an issue to look up"
git init -q --bare "$TMP/agree-origin-wip" >/dev/null 2>&1
git init -q --bare "$TMP/agree-origin-plain" >/dev/null 2>&1
# a ref needs an object; `hash-object -w` writes one straight into the bare repo (no worktree needed)
AGREE_WIPSHA="$(printf 'rescued\n' | git -C "$TMP/agree-origin-wip" hash-object -w --stdin 2>/dev/null)"
git -C "$TMP/agree-origin-wip" update-ref refs/wip/issue-4242-briefgate "$AGREE_WIPSHA" 2>/dev/null
mkdir -p "$TMP/agree-keyed-wt" "$TMP/agree-keyed-cwd"
git -C "$TMP/agree-keyed-wt" init -q >/dev/null 2>&1
git -C "$TMP/agree-keyed-wt" remote add origin "$TMP/agree-origin-wip" 2>/dev/null
git -C "$TMP/agree-keyed-cwd" init -q >/dev/null 2>&1
git -C "$TMP/agree-keyed-cwd" remote add origin "$TMP/agree-origin-plain" 2>/dev/null
bash "$GATE" --wip-refs 4242 "$TMP/agree-keyed-wt" 2>/dev/null | grep -q 'refs/wip/issue-4242-briefgate'; ck $? "§J fixture: the KEYED worktree's origin really holds a rescued WIP ref for 4242, answered OFFLINE by a local bare repo"
AGREE_EMPTY_OUT="$(env -u REPO -u CLAIM_REPO bash "$GATE" --wip-refs 4242 "$TMP/agree-keyed-cwd" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [ -z "$AGREE_EMPTY_OUT" ]; ck $? "§J fixture: …and the OTHER repository answers a VERIFIED empty refs/wip read (rc=$rc, empty answer and no UNVERIFIED warning)"
AGREE_EMPTY_CHECK="$( cd "$TMP/agree-keyed-cwd" && env -u REPO -u CLAIM_REPO bash "$GATE" --check "$AGREE_KEYED" worker 2>&1 )"; rc=$?
[ "$rc" -eq 0 ] && ! grep -qE 'UNVERIFIED|UNMEASURED|could not be read' <<<"$AGREE_EMPTY_CHECK"; ck $? "(J31) the cheap check with NO repo argument, run from the VERIFIED-EMPTY checkout, ADMITS the keyed brief (rc=$rc, no UNVERIFIED warning) — the measurement is a property of the caller's tree"
AGREE_REPO_OUT="$(env -u REPO -u CLAIM_REPO bash "$GATE" --check "$AGREE_KEYED" worker 0 "$TMP/agree-keyed-wt" 2>&1)"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J32) …and the SAME brief, the SAME bytes, refused (rc=$rc) once the repository is NAMED — so the fourth positional is what changes the verdict, not the brief"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED\|CONTRADICTS `refs/wip/\*`' <<<"$AGREE_REPO_OUT"; ck $? "(J33) …and it refuses for the RIGHT reason, naming the rescued ref it found"
# ── NOW THE DISPATCH PATH, WHICH IS WHERE THE FOURTH POSITIONAL LIVES. Driven from the repository that
# holds NO rescued WIP: a dispatcher that measured ITS OWN cwd would admit here, and one that measures
# the worktree it will `cd` into must refuse. That is `nonblocking-dispatch.sh:206` under test.
AGREE_D_OUT="$( cd "$TMP/agree-keyed-cwd" && env -u REPO -u CLAIM_REPO -u O_WORK O="$TMP/agree-o" \
  bash "$NB" agreerepo "$TMP/agree-keyed-wt" "$AGREE_KEYED" 5 2>&1 )"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(J34) the DISPATCHER, driven from that same no-WIP checkout, still REFUSES (rc=$rc) — it measures the WORKTREE it will use, not the caller's tree"
grep -q 'CONTRADICTS `refs/wip/\*`' <<<"$AGREE_D_OUT"; ck $? "(J35) …and its refusal names the rescued ref, so the arm above is a refusal about the repository and not an unrelated 80"
# ── THE MUTATION. This is the row that did not exist: revert the fourth positional and (J34) must FAIL.
# The mutant is the SHIPPED dispatcher with one argument removed, in a faithful sibling directory
# (every `*.sh` and `lib/` symlinked, so `$SELF`-relative resolution — `gate-policy.sh`,
# `reviewer-preflight.sh`, `lib/bounded.sh` — is the real one and the ONLY difference is the edit).
# ⛔ THE `lib` SYMLINK SOURCE IS `$HERE/..`, NOT `$HERE`: `brief_gate_bounded` resolves
# `$(dirname $BASH_SOURCE)/../lib/bounded.sh`, i.e. `scripts/lib/` — there is no
# `scripts/orchestrator-harness/lib`. Symlinking `$HERE/lib` made a DANGLING link, so the bounding
# layer fell through to `$AGENT_INFRA_PATH`/`$HOME`; on a lane box with `$AGENT_INFRA_PATH` exported
# that accidentally resolved and the arms were green, and on CI (where it is unset) `--wip-refs`
# returned 2 UNMEASURED, the mutant's gate ADMITTED, and (J41) went RED — measured, which is why the
# fixture below now ASSERTS the bounding layer resolves instead of trusting a symlink to be one.
AGREE_MUT_ROOT="$TMP/agree-mut-root"
AGREE_MUT_DIR="$AGREE_MUT_ROOT/scripts/orchestrator-harness"
AGREE_MUT_O="$TMP/agree-mut-o"
mkdir -p "$AGREE_MUT_DIR" "$AGREE_MUT_O"
for _f in "$HERE"/*.sh; do ln -s "$_f" "$AGREE_MUT_DIR/$(basename "$_f")" 2>/dev/null; done
[ -d "$HERE/../lib" ] && ln -s "$HERE/../lib" "$AGREE_MUT_ROOT/scripts/lib" 2>/dev/null
# Forwarder keeps the shipped dispatcher and forwards the real checker call with ONLY the checkout
# argument omitted. No logging plumbing: the behavioral outcome is graded below.
rm -f "$AGREE_MUT_DIR/brief-gate.sh"
cat > "$AGREE_MUT_DIR/brief-gate.sh" <<EOS
#!/usr/bin/env bash
_gate='$GATE'
if [ "\${1:-}" = "--check" ] && [ "\$#" -ge 5 ]; then
  bash "\$_gate" "\$1" "\$2" "\$3" "\$4"
  exit \$?
fi
bash "\$_gate" "\$@"
EOS
chmod 755 "$AGREE_MUT_DIR/brief-gate.sh"
{
  printf 'brief_gate_lib() { printf "%%s/brief-gate.sh" "%s"; }\n' "$AGREE_MUT_DIR"
  printf 'brief_gate_role() { printf worker; }\n'
  printf 'run_agent() { echo "INERT_WORKER=1" >> "$2"; return 0; }\n'
} > "$AGREE_MUT_O/spawn-gate.sh"
mkdir -p "$AGREE_MUT_O/bg" "$AGREE_MUT_O/state" "$TMP/agree-mut-home"
AGREE_MUT_NB="$AGREE_MUT_DIR/nonblocking-dispatch.sh"
agree_mutant() { # <cwd> <name> — drive the SHIPPED dispatcher through the isolated forwarder
  local _cwd="$1" _n="$2" _b="$TMP/agree-mut-$2.md"
  cp "$AGREE_KEYED" "$_b"
  ( cd "$_cwd" && env -u REPO -u CLAIM_REPO -u O_WORK O="$AGREE_MUT_O" \
      GP_QUIET=1 GP_LOG="$AGREE_MUT_O/gate-policy.jsonl" \
      HOME="$TMP/agree-mut-home" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
      NB_START_SETTLE=2 bash "$AGREE_MUT_NB" "$_n" "$TMP/agree-keyed-wt" "$_b" 5 2>&1 )
}
AGREE_M_OUT="$(agree_mutant "$TMP/agree-keyed-cwd" agreemutcwd)"; rc=$?
[ "$rc" -eq 0 ] \
  && ! grep -qE 'UNVERIFIED|UNMEASURED|could not be read' <<<"$AGREE_M_OUT"; ck $? "(J37) the real checker, with ONLY the checkout argument omitted, admits from the VERIFIED-EMPTY peer caller with no UNVERIFIED warning (dispatcher rc=$rc)"
[ "$rc" -eq 0 ] \
  && grep -qxF 'INERT_WORKER=1' "$AGREE_MUT_O/bg/agreemutcwd.log" 2>/dev/null \
  && ! grep -q 'CONTRADICTS' <<<"$AGREE_M_OUT"; ck $? "(J39) NEGATIVE CONTROL: (J34) now FAILS — with the checkout argument omitted the real checker measures the EMPTY peer caller and admits it with the inert worker, so it no longer names the CONTRADICTION"
grep -q 'refs/wip/issue-4242-briefgate' <<<"$AGREE_M_OUT"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(J40) …and the admitted output does NOT name the rescued ref, so (J35) was carrying this arm alone"
AGREE_M2_OUT="$(agree_mutant "$TMP/agree-keyed-wt" agreemutwt)"; rc=$?
[ "$rc" -eq 80 ] \
  && grep -q 'CONTRADICTS `refs/wip/\*`' <<<"$AGREE_M2_OUT"; ck $? "(J41) …while the SAME fixture, run with its cwd at the worktree that HOLDS the ref, still refuses 80 (rc=$rc) — so (J39)'s change is the repository AXIS, and the gate itself is intact"
grep -q 'refs/wip/issue-4242-briefgate' <<<"$AGREE_M2_OUT"; ck $? "(J42) …naming the same rescued ref, which the omitted checkout argument lost when the caller was the empty peer"
# An UNAVAILABLE peer is the approved warning, distinct from the verified-empty peer above.
AGREE_MISSING="$TMP/agree-keyed-missing"; mkdir -p "$AGREE_MISSING"
git -C "$AGREE_MISSING" init -q 2>/dev/null
git -C "$AGREE_MISSING" remote add origin "$TMP/agree-origin-missing.git" 2>/dev/null
AGREE_MISSING_OUT="$(env -u REPO -u CLAIM_REPO bash "$GATE" --check "$AGREE_KEYED" worker 0 "$AGREE_MISSING" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'UNVERIFIED' <<<"$AGREE_MISSING_OUT"; ck $? "(J43) the cheap check on an UNAVAILABLE peer admits with the approved UNVERIFIED warning (rc=$rc), distinct from the verified-empty admission of (J31)"
AGREE_REAL_O="$TMP/agree-real-o"; mkdir -p "$AGREE_REAL_O/bg" "$AGREE_REAL_O/state"
{
  printf '. "%s"\n' "$HERE/spawn-gate.sh"
  printf 'brief_gate_lib() { printf "%%s" "%s"; }\n' "$GATE"
  printf 'brief_gate_role() { printf worker; }\n'
  printf 'run_agent() { echo "INERT_WORKER=1" >> "$2"; return 0; }\n'
} > "$AGREE_REAL_O/spawn-gate.sh"
AGREE_MISS_BRIEF="$TMP/agree-missing-brief.md"; cp "$AGREE_KEYED" "$AGREE_MISS_BRIEF"
AGREE_MISS_DISP="$( cd "$TMP/agree-keyed-cwd" && env -u REPO -u CLAIM_REPO -u O_WORK O="$AGREE_REAL_O" \
    GP_QUIET=1 GP_LOG="$AGREE_REAL_O/gate-policy.jsonl" HOME="$TMP/agree-mut-home" \
    MAX_LOAD=1000 DISK_MIN_FREE_MB=1 NB_START_SETTLE=2 \
    bash "$NB" agreemissing "$AGREE_MISSING" "$AGREE_MISS_BRIEF" 5 2>&1 )"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'UNVERIFIED' <<<"$AGREE_MISS_DISP" \
  && grep -qxF 'INERT_WORKER=1' "$AGREE_REAL_O/bg/agreemissing.log" 2>/dev/null; ck $? "(J44) the actual dispatcher with an UNAVAILABLE peer admits with UNVERIFIED and runs the inert worker (rc=$rc), while the verified-empty run in (J37) carried no warning"

echo
echo "§K the VALIDATOR NAMES ITSELF — two copies at two revisions are distinguishable (#4152 residual)"
# ⛔ WHY THIS SECTION EXISTS. `nonblocking-dispatch.sh` resolves `brief-gate.sh` from FOUR homes, while an
# author runs whatever `./brief-gate.sh` their own checkout holds — so one brief can be judged by two
# different validators. Until this section's subject landed, nothing in either output said WHICH copy
# judged: a green cheap check and a refusing dispatcher were indistinguishable in provenance, the
# documented "identical but surprising" signature of a stale/duplicated validation path. The refusal
# block now names the executing copy's CONTENT DIGEST (not a git sha: the copy that refuses in
# production is `$O/brief-gate.sh`, a seeded file in no repository) — so two skewed copies print two
# different lines, and the author is sent to the copies instead of re-authoring a correct brief.
gate_selfid() { # gate_selfid <file> — the same portable order the gate itself uses
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" 2>/dev/null | cut -c1-12
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" 2>/dev/null | cut -c1-12
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" 2>/dev/null | awk '{print $NF}' | cut -c1-12
  fi
}
K_SELF="$(gate_selfid "$GATE")"
K_OUT="$(bash "$GATE" --check "$TMP/no-pw.txt" 2>&1)"
grep -q "validator: brief-gate.sh @ ${K_SELF:-unresolved}" <<<"$K_OUT"; ck $? "(K1) the REFUSAL names the copy that produced it — \`validator: brief-gate.sh @ ${K_SELF:-unresolved}\` — computed from the file's own bytes"
[ -n "$K_SELF" ]; ck $? "(K2) …and that digest is confirmed INDEPENDENTLY here (a constant or a copy of the message would not survive this row)"
# the property the whole line exists for: two copies whose BYTES differ must print DIFFERENT identifiers
K_COPY="$TMP/agree-gate-copy.sh"
cp "$GATE" "$K_COPY"; printf '\n# one differing byte is one different revision\n' >> "$K_COPY"
K_COPYID="$(env -u REPO -u CLAIM_REPO bash "$K_COPY" --check "$TMP/no-pw.txt" 2>&1)"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(K3) …a COPY of the validator, one comment line different, still refuses (rc=$rc) — so the rows below compare two real refusals"
grep -q "validator: brief-gate.sh @ ${K_SELF:-unresolved}" <<<"$K_COPYID"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(K4) …and names a DIFFERENT identifier — two copies at two revisions are told apart by the refusal itself, which is the entire point (#4152: 'which copy refused me?' was a 6 h 32 m hunt)"
# MUTATION: pin the identifier to a constant and (K4) must FAIL — that is what makes (K4) reachable
K_MUT="$TMP/agree-gate-constid.sh"
sed 's|^  printf .%s @ %s. "$(basename "$f")" "${h:-unresolved}"$|  printf "%s @ %s" "$(basename "$f")" 000000000000|' "$GATE" > "$K_MUT"
diff -q "$GATE" "$K_MUT" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ]; ck $? "(K5) the CONSTANT-IDENTIFIER mutation really changed the validator (its anchor still matches at this head)"
K_MUTID="$(env -u REPO -u CLAIM_REPO bash "$K_MUT" --check "$TMP/no-pw.txt" 2>&1)"; rc=$?
[ "$rc" -eq 80 ]; ck $? "(K6) …and it still REFUSES (rc=$rc) — an identification aid must never be load-bearing on the verdict, so this row proves the mutation moved the identifier and not the refusal"
grep -q '@ 000000000000$' <<<"$K_MUTID"; ck $? "(K7) …because it now prints the constant, i.e. (K4) fails under it"
K_USAGE="$(bash "$GATE" --no-such-verb 2>&1)"; rc=$?
[ "$rc" -eq 78 ]; ck $? "(K8) an unknown verb is still the cannot-verify exit 78 (rc=$rc), so the usage rows below are the ones a caller actually sees"
grep -q 'must be the SAME brief-gate.sh file' <<<"$K_USAGE"; ck $? "(K9) …and the usage text states the precondition that makes a green cheap run evidence about a dispatch: both callers must be the SAME FILE (the repo argument alone makes the measurement tree-independent, not copy-independent)"



echo
echo "§D the WIRING — driven, with a stub pi/cmux: the assertion is that NO AGENT RAN"
# ── the stub `pi` records every invocation, so "refused" is proven by ABSENCE, and the admitted
#    control proves the machinery under it actually works (a negative assert alone passes on a tree
#    where nothing exists — the #1884 review's finding, applied here).
mkdir -p "$TMP/bin" "$TMP/o/state" "$TMP/fakehome"
printf '#!/bin/sh\necho "PI_RAN" >> "$PI_LOG"\nexit 0\n' > "$TMP/bin/pi"; chmod +x "$TMP/bin/pi"
export PI_LOG="$TMP/pi.log"
# ⛔ THE CREATION BACK-PRESSURE GATE NEEDS A READING AND A REPO — NOT AN OFF SWITCH (#2409). `run_agent`
# measures the repo's landing ratio through `gh` immediately before any spawn, and this suite drives the
# SHIPPED helper from whatever checkout the runner started in: on a repo over its ceiling every positive
# control below is refused by the LAND-BACKLOG gate instead of running (MEASURED on this box: 66 open /
# 2.3 landings, so `good-brief: rc=74 started=0` and `!! positive control did NOT run pi`). Supplying the
# reading is the fix `spawn-gate.test.sh` established (#2333 review: an env var that opens a gate is not
# a gate), and the repo is supplied for the same reason — a driver run from a directory with no GitHub
# origin makes `land_backlog_repo` unreadable and refuses there too.
printf '#!/bin/sh\ncase "$*" in\n  *state=open*) echo 0 ;;\n  *state=closed*) : ;;\n  *) exit 1 ;;\nesac\n' > "$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
FIXREPO="$TMP/repofix"; mkdir -p "$FIXREPO"
git init -q "$FIXREPO" && git -C "$FIXREPO" remote add origin https://github.com/owner/repo.git
# drive_run_agent <brief> — the SHIPPED run_agent, with the load probe pinned and a stub pi.
drive_run_agent() { # drive_run_agent <brief-file>
  : > "$PI_LOG"
  ( cd "$FIXREPO" && PATH="$TMP/bin:$PATH" O="$TMP/o" HOME="$TMP/fakehome" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
    bash -c '. "$1"; load1() { printf "1"; }; run_agent 1 "$2" "$3" "brief-gate test" >/dev/null 2>&1
             printf "rc=%s started=%s" "$?" "$AGENT_STARTED"' _ "$HERE/spawn-gate.sh" "$TMP/ra.log" "$1" )
}
res="$(drive_run_agent "$TMP/no-research.txt")"
[ "$res" = "rc=80 started=0" ]; ck $? "run_agent REFUSES an invalid brief: 80, AGENT_STARTED=0 ($res)"
[ -s "$PI_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and the model was NOT invoked (the stub pi wrote nothing)"
grep -q 'brief-gate' "$TMP/ra.log"; ck $? "…and the refusal is in the agent log, where an operator greps for the item"
grep -q 'NOT a capacity refusal' "$TMP/ra.log"; ck $? "…and says it is NOT a capacity refusal (the remedy is the brief, not the box)"
ROWS=0; [ -s "$TMP/o/state/walltime.tsv" ] && ROWS="$(wc -l < "$TMP/o/state/walltime.tsv" | tr -d ' ')"
[ "$ROWS" = "0" ]; ck $? "…and NO walltime row is written (a refused brief must not fabricate a zero-duration sample)"
res="$(drive_run_agent "$CANON")"
[ "$res" = "rc=0 started=1" ]; ck $? "POSITIVE CONTROL: run_agent ADMITS a valid brief and the agent RUNS ($res)"
grep -q 'PI_RAN' "$PI_LOG"; ck $? "…the stub pi really ran (the refusal above is evidence, not a vacuous green)"
# Fail-closed on a MISSING validator: copy the helper alone into a directory with no brief-gate.sh and
# an isolated HOME, so the search cannot reach a real installed copy. 78 = cannot verify, and the log
# must say so — a gate that silently passes when it cannot find its rules is the failure mode this
# whole layer exists to prevent.
# ⛔ AND AN ISOLATED `$HOME` IS NOT ENOUGH — `$AGENT_INFRA_PATH` IS A FIFTH SEARCH ROOT (#1881 LANE,
# measured on a cell). `spawn-gate.sh`/`lane.sh` also resolve the validator under
# `\$AGENT_INFRA_PATH/scripts/orchestrator-harness`, and `AGENTS.md` makes exporting that variable a
# PREREQUISITE of this repo — so on every dev box and every cell these arms found the REAL checkout's
# validator, ran it, and reported `rc=0 started=1`, i.e. they reddened exactly where the variable is
# set and passed on a clean runner. Same class as the suite-side defect this lane fixed in
# `scripts/test_cmux_payload.py`: a fixture that inherits ambient env cannot make a claim about
# isolation. `env -u` is the isolation the arm already claimed.
mkdir -p "$TMP/nolib"
cp "$HERE/spawn-gate.sh" "$TMP/nolib/"
: > "$PI_LOG"
# ⛔ AND $AGENT_INFRA_PATH (measured on a developer box, 2026-10-28: rc=0 started=1 — the arm's whole
# claim is that the search cannot reach a real installed copy, and `brief_gate_lib` consults
# `$AGENT_INFRA_PATH/scripts/orchestrator-harness/brief-gate.sh` as its THIRD home, which an isolated
# HOME does not cover. `env -u` is what clears it here, and it is the same isolation the arm claims.)
# ⛔ AND THE MEMORY FLOOR IS NEUTRALISED (`MEM_MIN_AVAIL_MB=1`), for the reason the disk and load
# confounders are: this arm is about the BRIEF gate's cannot-verify path, and the memory gate sits at
# the SAME spawn point (#2387), so on a box below its 2048 MB floor the spawn is refused 81 before the
# validator is ever sought and the suite reports its own subject as broken. One line, same shape the
# sibling suites carry. (Both isolation idioms merged: main's `env -u AGENT_INFRA_PATH` is the one the
# note above documents — an empty assignment and `env -u` drive the same not-found path.)
res="$( cd "$FIXREPO" && env -u AGENT_INFRA_PATH PATH="$TMP/bin:$PATH" O="$TMP/o2" HOME="$TMP/fakehome" PI_LOG="$PI_LOG" MAX_LOAD=1000 MEM_MIN_AVAIL_MB=1 DISK_MIN_FREE_MB=1 \
  bash -c '. "$1"; load1() { printf "1"; }; run_agent 1 "$2" "$3" "no validator" >/dev/null 2>&1
           printf "rc=%s started=%s" "$?" "$AGENT_STARTED"' _ "$TMP/nolib/spawn-gate.sh" "$TMP/nolib.log" "$CANON" )"
[ "$res" = "rc=78 started=0" ]; ck $? "a MISSING validator is 78/cannot-verify, not a pass ($res)"
[ -s "$PI_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and no agent ran on cannot-verify either"
grep -q 'CANNOT VERIFY' "$TMP/nolib.log"; ck $? "…and the log says the gate could not find its own rules (not 'the brief is bad')"

# ── merge-one.sh's reviewer path (#4416): merge-one.sh no longer carries a private `run_agent()` —
# it sources `spawn-gate.sh` and runs its reviewer through the single gated `run_agent()` with
# `KIND=reviewer` and `BRIEF_ROUND="$REVIEW_ROUND"`. Pin the port, then drive `spawn-gate.sh::run_agent()`
# under `KIND=reviewer` including round-4+ `COMPARABLES:` forwarding via `BRIEF_ROUND`.
grep -qE '^run_agent\(\)' "$HERE/merge-one.sh" && rc=1 || rc=0
ck $? "merge-one.sh no longer defines a private run_agent() (#4416)"
grep -qF '. "$SELF/spawn-gate.sh"' "$HERE/merge-one.sh"; ck $? "merge-one.sh sources spawn-gate.sh"
grep -qF 'BRIEF_ROUND="$REVIEW_ROUND"' "$HERE/merge-one.sh"; ck $? "merge-one.sh exports/sets BRIEF_ROUND from REVIEW_ROUND before run_agent"
drive_m1() { # drive_m1 <brief-file> [round]
  : > "$PI_LOG"
  ( cd "$FIXREPO" && PATH="$TMP/bin:$PATH" O="$TMP/o" HOME="$TMP/fakehome" PI_LOG="$PI_LOG" \
    KIND=reviewer BRIEF_ROUND="${2:-1}" LANE_PREFLIGHT=0 LANE_REGISTRY=0 \
    MAX_LOAD=1000 MEM_MIN_AVAIL_MB=1 DISK_MIN_FREE_MB=1 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
    bash -c '. "$1"; load1() { printf "1"; }; run_agent 1 "$2" "$3" "reviewer PR #1" >/dev/null 2>&1; printf "rc=%s started=%s" "$?" "$AGENT_STARTED"' \
      _ "$HERE/spawn-gate.sh" "$TMP/m1.log" "$1" )
}
res="$(drive_m1 "$TMP/no-contradiction.txt" 1)"
[ "$res" = "rc=80 started=0" ]; ck $? "spawn-gate.sh::run_agent (KIND=reviewer) REFUSES an invalid reviewer brief: 80, started=0 ($res)"
[ -s "$PI_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and the reviewer model was NOT invoked"
# ⛔ THE POSITIVE CONTROL USES THE REVIEWER BRIEF, NOT `$CANON` (agent-infra#3442): role `reviewer`
# requires the mutation block. And round-4+ requires `COMPARABLES:` forwarded through `BRIEF_ROUND`.
res="$(drive_m1 "$REV_CANON" 1)"
[ "$res" = "rc=0 started=1" ]; ck $? "POSITIVE CONTROL: spawn-gate.sh::run_agent (KIND=reviewer, BRIEF_ROUND=1) runs for a valid brief ($res)"
grep -q 'PI_RAN' "$PI_LOG"; ck $? "…and the stub pi really ran there too"
res="$(drive_m1 "$TMP/rev-vendor.txt" 4)"
[ "$res" = "rc=80 started=0" ]; ck $? "spawn-gate.sh::run_agent forwards BRIEF_ROUND=4 to brief-gate.sh and REFUSES a brief missing COMPARABLES: ($res)"
[ -s "$PI_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and no reviewer ran when BRIEF_ROUND=4 refused the brief"
res="$(drive_m1 "$TMP/rev-cmp.txt" 4)"
[ "$res" = "rc=0 started=1" ]; ck $? "POSITIVE CONTROL: BRIEF_ROUND=4 ADMITS a reviewer brief carrying COMPARABLES: ($res)"
grep -q 'PI_RAN' "$PI_LOG"; ck $? "…and the stub pi ran for the valid round-4 brief"

# ── nonblocking-dispatch.sh: the AUTHORED-brief path (pr-doctor + a human). The refusal must be in
# the FOREGROUND — the worker is backgrounded with `exec >/dev/null 2>&1`, so a refusal raised inside
# it would leave no trace and the caller would report a launch that never happened.
mkdir -p "$TMP/wt" "$TMP/bg-o/state" "$TMP/bg-o/gh-rest"
# ⛔ THE DISPATCHER'S WORKTREE NEEDS A GITHUB ORIGIN TOO (review cycle 2, P1). `nonblocking-dispatch.sh`
# `cd`s into it before `run_agent`, and `land_backlog_repo` derives owner/name from `$PWD`'s origin with
# NO env fallback (`repo-slug.sh`), so a plain `mkdir` directory makes the LAND-BACKLOG gate refuse with
# "UNREADABLE repo" and the worker exits 74 instead of launching (MEASURED: dispatcher rc=0, worker
# rc=74, stub pi never ran, and only the last assertion below noticed).
git init -q "$TMP/wt" && git -C "$TMP/wt" remote add origin https://github.com/owner/repo.git
NB="$HERE/nonblocking-dispatch.sh"
# ⛔ THE STUB `pi` GOES IN `$O/gh-rest`, AND THAT IS THE SCRIPT'S OWN SEAM, NOT A TRICK. The dispatcher
# exports `/opt/homebrew/bin:/usr/local/bin` AT THE FRONT of PATH (for the reason its comment gives:
# `spawn-gate.sh` derives the CPU count at SOURCE time), and then re-asserts `$O/gh-rest` ahead of that
# — so a stub in `$TMP/bin` is outranked by a real `pi` on this box. `$O/gh-rest` is the first
# directory on the resulting PATH, which makes it the only honest place to put one. (The visible
# symptom of getting this wrong: the "positive control" ran the REAL pi and wrote a real session.)
cp "$TMP/bin/pi" "$TMP/bg-o/gh-rest/pi"; chmod +x "$TMP/bg-o/gh-rest/pi"
: > "$PI_LOG"
out="$( cd "$FIXREPO" && O="$TMP/bg-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
       bash "$NB" bgtest "$TMP/wt" "$TMP/no-research.txt" 5 2>&1 )"; rc=$?
[ "$rc" -eq 80 ]; ck $? "nonblocking-dispatch.sh REFUSES an invalid brief in the FOREGROUND with 80 (rc=$rc)"
grep -q 'RESEARCH FIRST' <<<"$out"; ck $? "…and the teaching message reached the CALLER (not a detached log)"
[ ! -f "$TMP/bg-o/bg/bgtest.pid" ]; ck $? "…and NO worker was started (no pid file, so no launch to report)"
[ -s "$PI_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and no agent ran"
# ⛔ ITS OWN COPY OF THE FIXTURE, not `$CANON`. The dispatch below APPENDS the COMMIT-AS-YOU-GO
# section (#2981) to whatever brief it is handed — so handing it the shared `$CANON` mutated the
# suite's own canonical fixture mid-run, which is the kind of hidden coupling that makes a later
# arm's precondition true for a reason nobody chose. One brief, one test.
OKNB="$TMP/nonblocking-ok.txt"; cp "$CANON" "$OKNB"
out="$( cd "$FIXREPO" && O="$TMP/bg-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
       bash "$NB" bgok "$TMP/wt" "$OKNB" 20 2>&1 )"; rc=$?
[ "$rc" -eq 0 ]; ck $? "POSITIVE CONTROL: nonblocking-dispatch.sh LAUNCHES for a valid brief ($(printf '%s' "$out" | tail -1))"
# The worker is backgrounded; wait for its durable verdict rather than sleeping a guess.
for _i in $(seq 1 100); do [ -s "$TMP/bg-o/bg/bgok.rc" ] && break; sleep 0.1; done
[ "$(cat "$TMP/bg-o/bg/bgok.rc" 2>/dev/null)" = "0" ]; ck $? "…and the worker reached a SUCCESSFUL durable exit status (a 74 refusal also produces a file, so existence alone proves nothing)"
grep -q 'PI_RAN' "$PI_LOG"; ck $? "…with the stub pi actually invoked"

# ── §D.2 #2981 — the AUTHORED brief gets COMMIT AS YOU GO APPENDED, idempotently.
# The measured batch behind #2981 was five `prfix` workers dispatched through THIS path, and every one
# held its single commit for the end and was killed at its cap with 0 commits. The research contract
# above is REFUSED when absent (80) because a worker that never looked first is that gate's defect;
# this one is APPENDED, because an otherwise complete authored brief must not become a dead dispatch
# over one missing sentence — so the assertion is on the FILE the worker receives, not the source.
DELIVERY_HEAD="$(bash "$HERE/reviewer-preflight.sh" --delivery-brief bg | head -1)"
[ -n "$DELIVERY_HEAD" ]; ck $? "the delivery section renders a heading ($(printf '%.40s' "$DELIVERY_HEAD"))"
AUTH="$TMP/authored.txt"; cp "$CANON" "$AUTH"
grep -qF -- "$DELIVERY_HEAD" "$AUTH"; rc=$?
[ "$rc" -ne 0 ]; ck $? "fixture: the authored brief does NOT already carry the section (so the append is what puts it there)"
cd "$FIXREPO" && O="$TMP/bg-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
  bash "$NB" bgdelivery "$TMP/wt" "$AUTH" 20 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "…and a dispatch through nonblocking-dispatch.sh still LAUNCHES (rc=$rc)"
for _i in $(seq 1 100); do [ -s "$TMP/bg-o/bg/bgdelivery.rc" ] && break; sleep 0.1; done
grep -qF -- "$DELIVERY_HEAD" "$AUTH"; ck $? "…and the brief the worker received CARRIES it (appended, never refused)"
[ "$(grep -cF -- "$DELIVERY_HEAD" "$AUTH")" -eq 1 ]; ck $? "…exactly once"
# ⛔ IDEMPOTENCE IS THE POINT: a re-dispatch on the same brief file must not grow it. Without this arm
# an append that concatenated the section on every attempt would pass every assertion above.
cd "$FIXREPO" && O="$TMP/bg-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
  bash "$NB" bgdelivery2 "$TMP/wt" "$AUTH" 20 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(grep -cF -- "$DELIVERY_HEAD" "$AUTH")" -eq 1 ]; ck $? "…and a SECOND dispatch does NOT append a second copy (idempotent, rc=$rc)"
# The worker is backgrounded: wait for its durable verdict, as every sibling arm does. Without this
# the provider-lane guard below reads `bgdelivery2.log` mid-worker (`[agent] provider=` is written at
# the agent spawn, `.rc` at exit) and reddens a loaded shard while nothing is broken (review, cycle 2).
for _i in $(seq 1 100); do [ -s "$TMP/bg-o/bg/bgdelivery2.rc" ] && break; sleep 0.1; done
# ⛔ THE ROLE IS THE KIND'S, NOT A HARDCODED ONE (this PR's review, cycle 1 — P2). This dispatch passes
# FOUR arguments, so `$WK` is the documented `bg` default and the role must be `bg`. It used to render
# `prfix` unconditionally, which told an `ai-drainer.sh` hygiene lane "Your PR is ALREADY OPEN" — a
# false statement about a worker that owns no PR. Asserted BOTH ways so neither sentence can be
# silently swapped back: the `bg` claim is absent, and the conditional one is present.
case "$(cat "$AUTH")" in *"Your PR is ALREADY OPEN"*) rc=0;; *) rc=1;; esac
[ "$rc" -ne 0 ]; ck $? "…and a 4-arg (bg) dispatch does NOT get the prfix claim 'Your PR is ALREADY OPEN'"
grep -qF 'already has an open PR, commit and push onto it' "$AUTH"; ck $? "…it gets the bg role's CONDITIONAL PR sentence instead"
# …and the other side of the same arm: a declared `prfix` dispatch DOES get the prfix sentence. Without
# this, a regression that rendered `bg` for everything would pass every assertion above.
AUTH_PRFIX="$TMP/authored-prfix.txt"; cp "$CANON" "$AUTH_PRFIX"
cd "$FIXREPO" && O="$TMP/bg-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
  bash "$NB" bgdelivery3 "$TMP/wt" "$AUTH_PRFIX" 20 prfix >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "…and a DECLARED prfix dispatch still LAUNCHES (rc=$rc)"
for _i in $(seq 1 100); do [ -s "$TMP/bg-o/bg/bgdelivery3.rc" ] && break; sleep 0.1; done
grep -qF 'Your PR is ALREADY OPEN' "$AUTH_PRFIX"; ck $? "…and IT gets the prfix role (the role follows \$WK, both directions)"
case "$(cat "$AUTH_PRFIX")" in *"already has an open PR, commit and push onto it"*) rc=0;; *) rc=1;; esac
[ "$rc" -ne 0 ]; ck $? "…never the bg sentence (so the two arms cannot both pass on one hardcoded role)"
# ⛔ THE COLLISION THE ROLE-INVARIANT HEADING COULD NOT SEE (this PR's review, cycle 2 — P2). The
# heading is IDENTICAL in all three roles, so a heading-only idempotency test declares a brief complete
# when it carries ANOTHER role's copy. This is the reachable instance, not a hypothetical: the controller
# template is pinned to the `lane` render, a controller authors its brief by copying it, and
# `pr-doctor.py` dispatches that same file as `prfix` — so before the fix the heading matched, nothing
# was appended, and the worker was ordered to open a PR it ALREADY HAS (#2148/#2325's exact class).
# Build the fixture FROM the real template so the arm cannot drift away from the artifact it describes.
AUTH_TMPL="$TMP/authored-from-template.txt"; cp "$ROOT/templates/LANE-BRIEF.md" "$AUTH_TMPL"
grep -qF 'Open the PR as soon as the first commit is pushed' "$AUTH_TMPL"; ck $? "template fixture: the controller template carries the LANE PR sentence (that is what makes the collision reachable)"
case "$(cat "$AUTH_TMPL")" in *"Your PR is ALREADY OPEN"*) rc=0;; *) rc=1;; esac
[ "$rc" -ne 0 ]; ck $? "template fixture: …and NOT the prfix one"
cd "$FIXREPO" && O="$TMP/bg-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
  bash "$NB" bgdelivery4 "$TMP/wt" "$AUTH_TMPL" 20 prfix >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "…and a prfix dispatch over a template-derived (lane) brief still LAUNCHES (rc=$rc)"
for _i in $(seq 1 100); do [ -s "$TMP/bg-o/bg/bgdelivery4.rc" ] && break; sleep 0.1; done
grep -qF 'Your PR is ALREADY OPEN' "$AUTH_TMPL"; ck $? "⛔ …and the brief the worker received NOW carries the prfix sentence (a role-invariant heading would have skipped the append)"
# ⛔ AND THE STALE ORDER IS MARKED SUPERSEDED, IN THAT ORDER (this PR's review, cycle 3 — P2). The arm
# above proves the CORRECT sentence ARRIVED; it cannot see the FALSE one still sitting above it
# ("Open the PR as soon as the first commit is pushed"). Asserting only arrival is half an assertion:
# append-only left the worker holding both, relying on a reading-order assumption nothing enforced.
# The append policy is NOT reversed — the author's bullet stays where its author put it — so what must
# now be true is that the worker meets the notice and THEN the true order, last.
grep -qF 'SUPERSEDES ANY COPY ABOVE THIS LINE' "$AUTH_TMPL"; ck $? "⛔ …and the stale lane order is MARKED SUPERSEDED (arrival alone cannot see the false order still above it)"
awk '/SUPERSEDES ANY COPY ABOVE THIS LINE/{m=NR} /Your PR is ALREADY OPEN/{if(!p)p=NR} END{exit !(m && p && p>m)}' "$AUTH_TMPL"
ck $? "…and the notice lands BEFORE the true sentence, so the last word the worker reads is the true one"
# The already-correct case must NOT gain a notice — its brief has no stale copy, so a notice there
# would be a false claim of its own (and it would break the byte-for-byte promise above).
case "$(cat "$AUTH_PRFIX")" in *"SUPERSEDES ANY COPY ABOVE THIS LINE"*) rc=0;; *) rc=1;; esac
[ "$rc" -ne 0 ]; ck $? "…and a brief that was ALREADY role-correct gets NO supersession notice (idempotent, no false claim)"
# ── §D.3 #2981 — THE HELPER IS RESOLVED LIKE EVERYTHING ELSE IN THIS FILE, NOT FROM `$SELF` ALONE.
# ⛔ THIS IS THE BOX-WIDE-STANDSTILL CLASS THE DISPATCHER ITSELF DOCUMENTS, ONE SCREEN ABOVE THE CODE
# UNDER TEST: "`$O` is seeded file by file, so a NEW dispatcher can run against an OLD
# `$O/spawn-gate.sh`" — and its brief-gate resolver searches FOUR homes for exactly that reason. A
# `$SELF`-only pin on `reviewer-preflight.sh` turns a half-seeded `$O` into "every dispatch on this
# box exits 78": the fleet stops dispatching, which is the outcome #2981 exists to prevent, caused by
# the rule that prevents it (`install.sh` names the same failure for `brief-gate.sh`). The fixture is
# the skew faithfully — every harness script seeded into one directory EXCEPT the helper, which is
# reachable only through `$AGENT_INFRA_PATH` — so a pin that only looks beside itself goes red here.
SKEW="$TMP/skew"; mkdir -p "$SKEW"
cp "$HERE"/*.sh "$SKEW"/ 2>/dev/null; cp "$HERE"/*.py "$SKEW"/ 2>/dev/null
rm -f "$SKEW/reviewer-preflight.sh"
[ -f "$SKEW/nonblocking-dispatch.sh" ] && [ ! -f "$SKEW/reviewer-preflight.sh" ]; ck $? "fixture: a seeded harness dir WITHOUT reviewer-preflight.sh (the half-synced \$O shape)"
SKEWBRIEF="$TMP/skew-brief.txt"; cp "$CANON" "$SKEWBRIEF"
out="$( cd "$FIXREPO" && O="$TMP/bg-o" AGENT_INFRA_PATH="$ROOT" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" MAX_LOAD=1000 DISK_MIN_FREE_MB=1 \
       bash "$SKEW/nonblocking-dispatch.sh" bgskew "$TMP/wt" "$SKEWBRIEF" 20 prfix 2>&1 )"; rc=$?
[ "$rc" -eq 0 ]; ck $? "⛔ …and the skew copy still LAUNCHES: the helper is found through the fallback homes, not \$SELF alone (rc=$rc: $(printf '%s' "$out" | tail -1))"
for _i in $(seq 1 100); do [ -s "$TMP/bg-o/bg/bgskew.rc" ] && break; sleep 0.1; done
grep -qF -- "$DELIVERY_HEAD" "$SKEWBRIEF"; ck $? "…and the worker's brief CARRIES the section, rendered by the helper it resolved (the fallback is not an empty pass)"
# ⛔ EVERY `nonblocking-dispatch.sh` WORKER IN THIS SECTION STAYED ON THE STUBBED PROVIDER LANE
# (#5051). Asserted on ALL SIX worker logs, not on `bgok` alone: the four delivery arms assert only
# `rc=0` and brief content — assertions a REAL codex lane satisfies — so an edit that drops the
# file-top `ENV_FILE` / `unset PI_LANE_*` isolation (see the header) from one of them would go GREEN
# while a live paid agent ran inside the test's own sandbox (MEASURED before the isolation: `[agent]
# provider=codex model=gpt-6.2-sol` in `bgok.log`, a real codex session, `PI_RAN` never written, bash
# shard 7 red). `[agent] provider=… model=…` is written by `run_agent()` only after every gate that
# can still refuse (`spawn-gate.sh:5283`), so its presence here is a real admission on the stub lane.
# The `run_agent` driver arms above (`$TMP/ra.log`, `$TMP/m1.log`) need no row of this shape: each
# already asserts `PI_RAN` in `$PI_LOG`, which a real codex lane never writes.
for _lg in bgok bgdelivery bgdelivery2 bgdelivery3 bgdelivery4 bgskew; do
  grep -q '^\[agent\] provider=deepseek model=deepseek-flash ' "$TMP/bg-o/bg/$_lg.log"; ck $? "…and $_lg stayed on the stubbed provider lane (deepseek/deepseek-flash), never a real binary out of the host's keys.env (#5051)"
done

# ── orch-send.sh + safe-send.sh: the pane-order paths. Stub `cmux` records every call, so "refused"
# is again proven by absence.
printf '#!/bin/sh\necho "CMUX_RAN $*" >> "$CMUX_LOG"\ncase "$1 $2" in "read-screen --workspace") echo "~/Documents/GitHub/agent-infra";; esac\nexit 0\n' > "$TMP/bin/cmux"
chmod +x "$TMP/bin/cmux"
export CMUX_LOG="$TMP/cmux.log"
: > "$CMUX_LOG"
PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" \
  bash "$ROOT/scripts/orch-send.sh" 00000000-0000-0000-0000-000000000000 test "just fix it, no research" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "orch-send.sh REFUSES an order with no research contract (rc=$rc)"
[ -s "$CMUX_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and cmux was never called (the refusal precedes target resolution — the defect is the brief, not the pane)"
: > "$CMUX_LOG"
# ⛔ THE STUB NEVER SUBMITS, SO WITHOUT A WINDOW THIS ARM WAITS ONE OUT (#1881 review P2). The stub
# `cmux` records calls and never names a session, so nothing can ever verify: `orch-send.sh` polls
# `read-screen` to its deadline (90 s default + the helper's two 2 s sleeps ≈ 95 s of a CI shard) and
# the assertion below — satisfied by the footer probe — uses none of it. `ORCH_SEND_VERIFY_TIMEOUT=0`
# is what the Python suite sets for the same reason: it changes WHAT the arm costs, not what it proves.
PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" ORCH_SEND_VERIFY_TIMEOUT=0 \
  bash "$ROOT/scripts/orch-send.sh" 00000000-0000-0000-0000-000000000000 test "@$CANON" >/dev/null 2>&1
[ -s "$CMUX_LOG" ]; ck $? "POSITIVE CONTROL: a compliant @file order passes the gate and reaches cmux"
: > "$CMUX_LOG"
PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" \
  bash "$ROOT/scripts/safe-send.sh" 00000000-0000-0000-0000-000000000000 test "$TMP/no-research.txt" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "safe-send.sh REFUSES a non-compliant brief file (rc=$rc)"
[ -s "$CMUX_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and cmux was never called there either"
# The ONE documented exemption: `--force` is the STOP route (see safe-send.sh's header). Pinned here
# so the exemption is a DECISION with a test, not an accident a later reader rediscovers.
: > "$CMUX_LOG"
PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" SAFE_SEND_DISPATCH=/bin/true \
  bash "$ROOT/scripts/safe-send.sh" 00000000-0000-0000-0000-000000000000 test "$TMP/no-research.txt" --force >/dev/null 2>&1
[ -s "$CMUX_LOG" ]; ck $? "…but --force (the documented STOP route) bypasses the brief gate — the exemption is pinned, not implied"

# ── safe-send.sh `--notice`: the ALERT route (review cycle 5, P1). The fleet's only controller alert
# (tools/fleet/outcome_canary.py) sends a MACHINE-COMPOSED message through safe-send.sh, and that
# message has no brief and no research question. With the gate unconditional every alert was refused
# 80 and then classified AMBIGUOUS by the canary — which SUPPRESSES — so the controller was never
# told. Two assertions, both driven, and they must move in opposite directions: the alert refuses
# WITHOUT the mode (so the exemption is a real mode and not a hole in the gate) and is admitted WITH
# it; and the no-pi guard still fires under --notice, because typing an alert into a bare shell
# EXECUTES. (A `--notice` that also skipped that guard would be the bug this file exists to prevent.)
ALERT="$TMP/alert.txt"; printf 'STALE PR: 999 has not moved in 3h\n' > "$ALERT"
: > "$CMUX_LOG"
PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" \
  bash "$ROOT/scripts/safe-send.sh" 00000000-0000-0000-0000-000000000000 outcome-canary "$ALERT" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "an ALERT with no research contract is still REFUSED without --notice (rc=$rc)"
[ -s "$CMUX_LOG" ]; rc=$?
[ "$rc" -ne 0 ]; ck $? "…and the pane was not even read (no exemption by accident)"
: > "$CMUX_LOG"
PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" SAFE_SEND_DISPATCH=/bin/true \
  bash "$ROOT/scripts/safe-send.sh" 00000000-0000-0000-0000-000000000000 outcome-canary "$ALERT" --notice >"$TMP/notice.out" 2>&1; rc=$?
{ [ "$rc" -ne 80 ] && [ "$rc" -ne 78 ]; }; ck $? "POSITIVE CONTROL: --notice passes the BRIEF gate for a machine-composed alert (rc=$rc)"
grep -q 'NO pi IN THIS PANE' "$TMP/notice.out"; ck $? "…and the no-pi guard is STILL in force under --notice (an alert typed into a bare shell would be EXECUTED)"
# ⛔ A BYPASS NOBODY CAN TYPO. An unknown mode must be a usage error, not a silent exemption: the next
# person who reaches for "--no-gate" would otherwise get a gate-free send and never learn it.
bash "$ROOT/scripts/safe-send.sh" ws label "$ALERT" --bogus >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ]; ck $? "an UNKNOWN mode is a usage error (2), never a silent exemption (rc=$rc)"

# ── safe-send.sh's PANE PROBE must accept the context budget pi actually draws (2026-10-31).
# The owner decision moved the clamp 300K → 800K, so a settled TUI renders `formatTokens(800000)`
# = `%/800k`; until this arm the probe's only literals were `/300k` and the model bullet, and the
# pre-existing `/300k` literal was equally untested. A probe that does not match the live footer
# reads a LIVE, settled lane as a bare login shell and REFUSES the send (rc 3) — the failure that
# motivated the literal. Driven, not grepped: the stub's LAST line carries the budget and NOTHING
# else the probe matches (no `• high` bullet, no model-bullet arm), so these arms flip only on the
# budget literals. `%/500k` is the negative control: a budget pi never draws is refused.
# ⛔ `%/1.0M` IS NOT A NICETY — it is the window this fleet PRESCRIBES for its own rollback
# (`models.json` contextWindow 800000 → 1000000, docs/ops/cost-config-policy.md §7.1 and
# watch-truncation.sh's printed procedure) and the shipped `kimi-k3` window (1,048,576). pi draws
# it as `1.0M`, NOT `1M` (`formatTokens`: `count < 1e6 → round(count/1000)+"k"`, else
# `(count/1e6).toFixed(1)+"M"`), so a tuple written from the `/1M` guess matches no footer at all:
# after the owner executes the rollback procedure every lane would read "NO pi IN THIS PANE" and
# every send would exit 3. `%/262k` is the other shipped non-deepseek window (`qwen3.8-max`,
# 262144 → pi renders `262k`); unlike the heartbeat's probe, safe-send's has NO `(auto)` or
# model-bullet rescue arm, so an unlisted window is an outright refusal. Pin every shipped window
# here, not just the current clamp.
# ⛔ THE LATER GATE MUST BE THE FIXTURE'S, NOT THIS HOST'S. `safe-send.sh` delegates busy/idle to
# `lane-guard.py`, whose `cmux` calls run through `lane-status.py`'s `env=CMUX` with four HARD-CODED
# absolute bin dirs PREPENDED to PATH (`_CMUX_BIN_DIRS` is `:49-54`; the prepend itself is `:58`,
# `CMUX["PATH"] = os.pathsep.join(_present + …)`, guarded by `:57 if _present:`). So the `$TMP/bin/cmux` stub below is
# SHADOWED wherever a real `cmux` sits in one of the four dirs that EXIST on the box — `/usr/local/bin` or
# `~/.local/bin` on a Linux box, `/opt/homebrew/bin` or the macOS app dir on a Mac — and is reached only
# when none of them holds one (CI: ubuntu-latest). This is NOT a Mac-only condition: measured on the
# Linux box this was diagnosed on, `cmux` resolves at `/usr/local/bin/cmux`, `/usr/local/bin` is one of
# the four, and the real gate therefore ran and satisfied the grep. Wherever it runs, its empty read
# produces the SAME message this arm wants, purely by accident. Measured both ways: the green was a
# property of the HOST, not of `safe-send.sh`.
#
# SO WHAT GETS PINNED HERE IS THE **CONSUMER** SIDE, AND ONLY THROUGH A SENTINEL. This arm pins
# `safe-send.sh:182-189`: that it READS `SAFE_SEND_GUARD` (`:182`), runs it (`:183`), and turns a
# non-zero rc (`:185`) into its `REFUSED … Not consumable` message with `exit 3` (`:189`). ⛔ But a fixture that emits the REAL gate's message cannot prove the
# seam was honoured at all — the real `lane-guard.py` emits `REFUSED [3.1s] pane UNREADABLE — busy/idle
# UNKNOWN, not idle`, which satisfies a bare `pane UNREADABLE` grep. Measured: deleting the seam
# (`GUARD="$SCRIPTS/lane-guard.py"`, so `SAFE_SEND_GUARD` is never read) left this suite at an IDENTICAL
# `118 passed, 1 failed` — the arm was grading the host again, one layer down. So the fixture prints a
# `FIXTURE-GUARD:` sentinel that the real gate never emits, and the positive arms assert on THAT. Re-run
# the same mutation after any edit here: it must go RED.
# The real `lane-guard.py` is STUBBED, not pinned: it has no host-independent seam to drive (`lane-status.py`
# hard-codes `_CMUX_BIN_DIRS` with no env override), which is precisely why the stub `cmux` could never
# reach it. ⛔ RESIDUAL, named rather than absorbed: on a host WITH `cmux` this arm used to execute the real
# gate incidentally, and on CI it always did; after this change NO arm in this suite executes
# `lane-guard.py`, so a regression in its busy/idle refusal ships with nothing red here. Tracked at #3524.
printf 'import sys\nprint("REFUSED [0.0s] FIXTURE-GUARD: pane UNREADABLE — busy/idle UNKNOWN, not idle")\nsys.exit(3)\n' > "$TMP/bin/fake-guard.py"
for _budget in '%/800k' '%/300k' '%/1.0M' '%/262k' '%/500k'; do
  printf '#!/bin/sh\necho "CMUX_RAN $*" >> "$CMUX_LOG"\ncase "$1 $2" in "read-screen --workspace") echo "~/Documents/GitHub/agent-infra"; echo "  deepseek-flash %s";; esac\nexit 0\n' "$_budget" > "$TMP/bin/cmux"
  chmod +x "$TMP/bin/cmux"
  : > "$CMUX_LOG"
  PATH="$TMP/bin:$PATH" CMUX_LOG="$CMUX_LOG" AGENT_INFRA_PATH="$ROOT" SAFE_SEND_DISPATCH=/bin/true \
    SAFE_SEND_GUARD="$TMP/bin/fake-guard.py" \
    bash "$ROOT/scripts/safe-send.sh" 00000000-0000-0000-0000-000000000000 pane-probe "$ALERT" --notice >"$TMP/probe.out" 2>&1; rc=$?
  if [ "$_budget" = '%/500k' ]; then
    grep -q 'NO pi IN THIS PANE' "$TMP/probe.out"; ck $? "negative control: a budget pi never draws (%/500k) is still REFUSED as 'no pi' (rc=$rc)"
    grep -q 'pane UNREADABLE' "$TMP/probe.out"; [ $? -ne 0 ]; ck $? "…and it never reaches the later busy/idle gate (the refusal is the pane probe's)"
  else
    # The observable is WHICH gate refused, not the exit code: the pane probe's refusal is the
    # "NO pi IN THIS PANE" message (exit 3), while the busy/idle gate that follows refuses with
    # "pane UNREADABLE" and ALSO exits 3 — so an rc-only assertion cannot tell them apart, and a
    # probe that rejected the live footer would print the message this arm forbids.
    grep -q 'NO pi IN THIS PANE' "$TMP/probe.out"; [ $? -ne 0 ]; ck $? "the pane probe ACCEPTS the live footer budget ${_budget} (it does not report 'NO pi IN THIS PANE')"
    # ⛔ THE SENTINEL IS THE POINT: 'pane UNREADABLE' alone is emitted by the REAL `lane-guard.py` too, so a
    # bare grep passes when `SAFE_SEND_GUARD` is ignored and the host's gate runs instead of the fixture.
    # 'FIXTURE-GUARD:' is a string the real gate never prints, so this assertion can only be satisfied by
    # the fixture the seam installed — re-run the seam-deletion mutation to confirm it goes red.
    grep -q 'FIXTURE-GUARD: pane UNREADABLE' "$TMP/probe.out"; ck $? "…and the refusal it DOES hit is the FIXTURE busy/idle gate, so the probe admitted ${_budget}"
    # ⛔ AND THE REFUSAL MUST REACH THE CALLER AS A REFUSAL. The two greps above are blind to the exit
    # code, so a `safe-send.sh` that prints its busy/idle refusal and then reports SUCCESS is green
    # everywhere — measured: mutating `safe-send.sh:189` `exit 3` → `exit 0` left this suite at an
    # IDENTICAL `118 passed, 1 failed`. That is the regression worth catching, because the rc IS the
    # verdict: `tools/fleet/outcome_canary.py:2944` renders it through `SAFE_SEND_RC`
    # (`0: "DELIVERED (consumed)"`, `3: "REFUSED (lane busy or state unknown)"`), so a refusal that
    # returned 0 would be recorded as delivered. (⛔ NOT `lane.sh`/`fix-one.sh`: they LAUNCH an agent and
    # never send into a pane — `grep -c safe-send` is 0 in both, and `lane-status.py` records that
    # `safe-send.sh` is manual-only now. Citing them here was a round-7 review finding.)
    # `-eq 3` pins the CODE, not the identity of the refuser: the pane probe's own refusals are also 3
    # (`safe-send.sh:130`, `:155`), and so is the real host gate's — which is why WHICH gate refused is
    # settled by the `FIXTURE-GUARD:` sentinel above and only there.
    [ "$rc" -eq 3 ]; ck $? "…and the busy/idle refusal is a REFUSAL to the caller (3), never a success (rc=$rc)"
  fi
done

# ── pr-doctor.py: the fleet's own generated worker brief must carry the contract, or every worker the
# beat spawns is refused. Driven through the module, not grepped from the source.
# ⛔ THE PROBE IS ISOLATED, AND ITS ISOLATION IS ASSERTED BELOW (agent-infra#2708, review). Before
# agent-infra#2708 `brief()`'s success path logged NOTHING, so an unisolated probe neither resolved the
# box's `brief-gate.sh` copies nor wrote anything outside the repo. Both changed: `research_section()`
# now `log()`s a provenance line ("rendered by <copy> and admitted by N validator(s)"), `log()` appends
# to `$STATE_DIR/pr-doctor.log` resolved AT CALL TIME from `HOME`, and `_brief_gate_paths()` widened the
# ladder to `$AGENT_INFRA_PATH` and the farm with a VETO from any rung that refuses. Unisolated, that is
# two defects in one line: this shard appends a fabricated provenance line to the operator's LIVE log
# (indistinguishable from a real pass's, naming a copy no pass used -- the class
# `test_pr_doctor.py::_clean_env` already closed for pytest), and its verdict becomes a statement about
# what this box happens to have installed. `O` an empty dir + a private `HOME` + no `AGENT_INFRA_PATH`
# leaves the TREE's own copy as the only rung, which is what the arm is about.
mkdir -p "$TMP/pd-o" "$TMP/fakehome"
out="$("$ROOT/../venv-brief-probe" 2>/dev/null; env -u AGENT_INFRA_PATH O="$TMP/pd-o" HOME="$TMP/fakehome" \
        python3 - "$ROOT" <<'PY' 2>/dev/null
import importlib.util, sys, os
root = sys.argv[1]
spec = importlib.util.spec_from_file_location("pd", os.path.join(root, "scripts", "pr-doctor.py"))
m = importlib.util.module_from_spec(spec); sys.modules["pd"] = m
spec.loader.exec_module(m)
pr = {"number": 7, "headRefOid": "a" * 40, "title": "t", "headRefName": "fix/x",
      "isCrossRepository": False}
b = m.brief(pr, "fix-ci", "check x")
assert b.strip(), "brief() returned nothing"
assert "## RESEARCH FIRST" in b, "pr-doctor's brief carries no research contract"
assert "CONTRADICTION TEST" in b, "pr-doctor's brief carries no contradiction test"
assert m.brief(pr, "no-such-action") == "", "an EMPTY order must stay empty (no phantom dispatch)"
open(os.path.join(sys.argv[1], ".pd-brief.txt"), "w").write(b)
print("ok")
PY
)"
# ⛔ THE SENTINEL IS THE LAST LINE, NOT THE WHOLE STREAM. `brief()` logs to STDOUT (`log()` in
# pr-doctor.py -- the operator log an agent-infra pass is read from), and agent-infra#2708 gave it one
# more line on that path: "brief: research contract rendered by <copy> and admitted by N validator(s)",
# which is what turns the measured 6h32m stale-copy stall into a one-line read. Comparing the ENTIRE
# capture to "ok" made that legitimate log line a red in this shard -- a test that fails because the
# capability got MORE observable. The probe still has to reach its final `print("ok")`, which is after
# every assert, so nothing is weakened: a failed assert or a crash leaves the last line short of "ok".
# Parameter expansion, not a pipe: `${out##*$'\n'}` has no subprocess to SIGPIPE. (This file sets only
# `set -u`; `run-bash-shards.sh` sets `pipefail` for ITSELF but spawns each shard as `bash "$1"`, a child
# that does not inherit it. `sigpipe-grep-guard` is repo-wide regardless, so the expansion stands on its
# own merits and not on a `pipefail` claim this file cannot make.)
[ "${out##*$'\n'}" = "ok" ]; ck $? "pr-doctor.py's generated brief carries the research contract (driven through brief())"
# ⛔ AND THE PROVENANCE LINE LANDS IN THE FIXTURE, NAMING THE TREE'S OWN COPY -- asserted by EFFECT,
# not by the presence of `HOME=`/`O=` above, and not by a prefix match either. Both halves of the
# defect are graded here because both are visible in the one line: WHERE it went (inside the private
# home, so the live operator log was never touched) and WHICH COPY it names (`_brief_gate_paths`,
# `pr-doctor.py:3470-3482`, resolves `$ROOT/scripts/orchestrator-harness/brief-gate.sh` and nothing
# else once `O` is an empty dir, `HOME` is private and `$AGENT_INFRA_PATH` is unset). Measured: a
# PREFIX-ONLY grep is green on a half-revert that keeps `HOME=` and drops `O=`/`env -u`, because the
# line still lands in the fixture -- it just names the BOX's copy and its validator count (the
# box-dependence half of the defect, unasserted). Pinning the whole line reds that half-revert, so the
# `O=` and `env -u` in the invocation above cannot rot silently. `-F`: `$ROOT` is a path, not a regex.
grep -qF "brief: research contract rendered by $ROOT/scripts/orchestrator-harness/brief-gate.sh and admitted by 1 validator(s)" \
  "$TMP/fakehome/.pi/agent/state/pr-doctor.log"; ck $? \
  "…and its provenance line names the TREE's own copy (1 validator) and lands in the FIXTURE, never the live log"
bash "$GATE" --check "$ROOT/.pd-brief.txt" worker >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "…and that generated brief PASSES the validator (worker role) (rc=$rc)"
rm -f "$ROOT/.pd-brief.txt"

# ── lane.sh: the GENERATED lane brief must pass the gate, and a missing validator must STOP the lane.
# LANE_DRY_RUN=1 is the shipped seam that renders the real brief without starting an agent (#2148).
mkdir -p "$TMP/lane-o"
# ⛔ THE LANE'S CWD MUST BE A CHECKOUT OF THE REPO AND BRANCH IT IS TOLD (agent-infra#2724/#2694):
# lane.sh asserts the worktree's own origin and its attached branch before writing a brief, so driving
# it from a bare `mktemp -d` refuses 72 and drops the three brief assertions below. Same fixture shape
# the sibling suites carry (reviewer-preflight, capacity-transfer, spawn-gate).
# ⛔ `init.defaultBranch` NAMES THE BRANCH, so the fixture is born ON the branch it is told
# (no worktree switch: this suite is run where a branch-state command is not available).
( cd "$TMP" && git -c init.defaultBranch=fix/research-first-gate init -q . \
    && git remote add origin https://github.com/daniel-ospina/agent-infra.git \
    && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init ) >/dev/null 2>&1
( cd "$TMP" && O="$TMP/lane-o" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" REAP_LANE_VENV_DISABLE=1 LANE_DRY_RUN=1 \
    bash "$HERE/lane.sh" 2258 fix/research-first-gate daniel-ospina/agent-infra ) >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "lane.sh --dry-run renders its brief and exits 0 (rc=$rc)"
bash "$GATE" --check "$TMP/lane-o/logs/prompt-2258.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "the GENERATED lane brief PASSES the research gate (the lane is actually told) (rc=$rc)"
grep -q '## RESEARCH FIRST' "$TMP/lane-o/logs/prompt-2258.txt"; ck $? "…and carries the section, not just the pre-flight line"
grep -q '#2258 research-first' "$TMP/lane-o/logs/lane-2258.log"; ck $? "…and the one-line pre-flight is in the lane LOG (what an operator greps)"
mv "$GATE" "$GATE.moved"
# ⛔ `env -u AGENT_INFRA_PATH`: see the note at the §"MISSING validator" arm — the variable is a
# documented fifth search root and is exported on every cell, so without this the "missing validator"
# fixture finds the REAL one and the arm refuses 72 (the worktree precondition) instead of 78.
# ⛔ AND THE BRANCH MUST BE THE ONE THE FIXTURE IS ON (measured: `fix/x` -> rc=72,
# `REPO_TARGET_REFUSED`, `branch-missing`). lane.sh asserts the checkout's own origin AND attached
# branch (#2724/#2694) BEFORE it looks for a validator, so a lane told a branch the fixture does not
# have is refused for the REPO-IDENTITY reason and never reaches the missing-validator path this arm
# is about — the assertion then reads as "the fail-closed arm is broken" when the arm had not run. The
# fixture is born on `init.defaultBranch=fix/research-first-gate` above; one word, same branch.
# ⛔ AND `env -u AGENT_INFRA_PATH` IS *STILL* NOT ENOUGH ON A BOX WITH A `keys.env` — A SIXTH ROOT IS THE
# BOX'S OWN CREDENTIAL FILE (review cycle 11, MEASURED on a cell). `lane.sh` sources `lane-env.sh`, which
# dots `${ENV_FILE:-$HOME/keys.env}` at top level under `set -a` BY DESIGN (`lane-env.sh:16-61`: the keys
# file is authoritative for credentials, exactly as `cloud-cell-supervisor.sh` treats it) — and a real
# `keys.env` carries `export AGENT_INFRA_PATH=/home/cmux/agent-infra`, which it RE-EXPORTS over the
# `env -u` above. The resolver then found `/home/cmux/agent-infra/scripts/orchestrator-harness/brief-gate.sh`,
# ran the REAL validator, and reported `rc=0` — so the arm read as "the fail-closed path is broken" on
# every cell and dev box while passing on a clean CI runner (which has no keys file), i.e. it reddened
# exactly where the variable is REAL. `ENV_FILE` is the seam `lane-env.sh` already exposes; pointing it
# at a path that does not exist is the isolation this arm claims, and it is the same `env -u` reasoning
# one layer further out: a fixture that inherits ambient state cannot make a claim about isolation.
( cd "$TMP" && env -u AGENT_INFRA_PATH ENV_FILE="$TMP/fakehome/no-keys.env" O="$TMP/lane-o2" PATH="$TMP/bin:$PATH" PI_LOG="$PI_LOG" REAP_LANE_VENV_DISABLE=1 LANE_DRY_RUN=1 \
    HOME="$TMP/fakehome" bash "$HERE/lane.sh" 2258 fix/research-first-gate daniel-ospina/agent-infra ) >/dev/null 2>&1; rc=$?
mv "$GATE.moved" "$GATE"
[ "$rc" -eq 78 ]; ck $? "a MISSING validator refuses the LANE with 78 (fail-closed: never a lane nobody asked to look first) (rc=$rc)"

# ── the authored template must be a COMPLIANT brief, or every controller that copies it authoring a
#    refused dispatch (the #2148 suite makes the same assertion for the reviewer section).
TEMPLATE="$ROOT/templates/LANE-BRIEF.md"
[ -f "$TEMPLATE" ]; ck $? "templates/LANE-BRIEF.md exists"
bash "$GATE" --check "$TEMPLATE" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "the controller brief template IS a compliant brief (the template cannot teach a refused shape) (rc=$rc)"
grep -q '^CONTRADICTION TEST:' "$TEMPLATE"; ck $? "…and carries the contradiction test as its own labelled line"

echo
echo "§I the fixer's TEST SCOPE contract — a red can be a TEST defect, not only a code defect (agent-infra#4309)"
# ⛔ §I, NOT §F: §F is the PRE-EXISTING non-vacuity section and §G cross-references it by name
# ("§G NON-VACUITY of §F"), so reusing the label made a CI line prefixed §F identify two unrelated
# blocks — and this PR's own review brief had to disambiguate by hand (review finding, P2).
# ⛔ THE MEASURED GAP THIS CLOSES. #4309: the generated fixer brief orders "add/adjust tests so they
# genuinely FAIL on the pre-fix code" and carried NOTHING that authorised the opposite move, so a lane
# facing a red had exactly ONE direction available — make the suite bigger. Every auto-dispatched fixer,
# every main-red lane, inherited that asymmetry (0 matches for bloat/product-output/test-quality wording
# across 190 harness scripts). The counterweight lives in the canonical `--section fixer` text because
# that is the ONE home both generated fixer briefs splice (`fix-one.sh`, `pr-sickness.sh`); this arm
# grades the SECTION — CONTENT, never a lane's obedience, which no test can assert.
FIX_SEC="$TMP/section-fixer.txt"
[ -s "$FIX_SEC" ]; ck $? "the fixer section fixture exists (rendered in §A from the shipped helper)"
grep -qF '## TEST SCOPE' "$FIX_SEC"; ck $? "the FIXER section carries a TEST SCOPE block"
# Each of the owner's required statements, asserted as content: a rewrite that keeps the heading and drops
# the licence (or the prohibition, or the exception) reddens here instead of shipping to every fixer.
grep -qF 'Product output / behaviour' "$FIX_SEC"; ck $? "…it names the side a red may legitimately defend: PRODUCT output / behaviour"
grep -qF 'incidental shape' "$FIX_SEC"; ck $? "…and the other side by name: an INCIDENTAL SHAPE"
for shape in 'a count' 'a line offset' 'an internal name' 'one letter of a lexicon'; do
  grep -qF -- "$shape" "$FIX_SEC"; ck $? "…spelling out an incidental it means ('$shape')"
done
grep -qF 'deleting such a test is a VALID fix' "$FIX_SEC"; ck $? "…CORRECTING OR DELETING an over-specific test is stated as a VALID fix (the whole counterweight)"
grep -qF 'making the suite bigger to make a red go away' "$FIX_SEC"; ck $? "…the failure mode is NAMED: making the suite bigger to make a red go away"
# ⛔ THE PROHIBITION IS NOT RELAXED BY THE NEW LICENCE — asserted so a later edit cannot read the block as
# "deletion is free" and drop the sentence that makes it a STATED correction instead of a quiet one.
grep -qF 'never weaken or delete an assertion SILENTLY' "$FIX_SEC"; ck $? "…and the existing prohibition is KEPT: never weaken or delete an assertion silently"
grep -qF 'docs/ONTOLOGY.md' "$FIX_SEC"; ck $? "…the exception names the ontology anchors (docs/ONTOLOGY.md)"
grep -qF 'docs/architecture/STORAGE-ARCHITECTURE.md' "$FIX_SEC"; ck $? "…and the storage-architecture anchors (docs/architecture/STORAGE-ARCHITECTURE.md)"
# ⛔ NO POSITIONAL CLAIM ABOUT THE REQUIREMENTS (review round 2, P2). The block used to open with "The
# requirements ABOVE include …", which is FALSE in the artifact the fixer reads: `fix-one.sh` splices this
# block near the TOP and lists the requirements well below it. The sentence is now position-free, and this
# arm pins that — restore the directional wording and it reddens. (No line count is quoted here on
# purpose: the distance depends on the delivery-brief splice, and a number in a comment rots — the earlier
# "~50 lines" was measured wrong once already.)
! grep -qF 'requirements above' "$FIX_SEC"; ck $? "…and it makes NO directional claim about where the requirements sit (false in the generated brief)"
# ⛔ THE OPENING SENTENCE IS A FACT ABOUT THE ROLE, NOT A REFERENCE INTO THE ARTIFACT (review rounds 2
# AND 3, both P2). Two earlier spellings were false in one of the two shapes this text ships in: "The
# requirements ABOVE include …" (false in the generated brief — the block is spliced near the top and
# the requirements are listed well BELOW it) and "The fixer requirements IN THIS BRIEF include …" (false
# in the standalone `--section fixer` render, which carries no requirements section at all). "A fixer
# must make tests FAIL on the pre-fix code" is true in both shapes.
# The two arms below pin BOTH halves: the current spelling (so a revert reddens) and the ABSENCE of each
# prior spelling (so an ADDITION of the old wording reddens too — an exact-sentence arm alone catches
# only a revert, which is the round-3 gap the reviewer named).
grep -qF 'A fixer must make tests FAIL on the pre-fix code' "$FIX_SEC"; ck $? "…it states the requirement as a fact about the ROLE (true in both ship-shapes), not a reference into the artifact"
! grep -qF 'in this brief' "$FIX_SEC"; ck $? "…and no self-reference to text 'in this brief' returns (absent from the standalone render)"
# ⛔ SCOPE, AND IT IS THE POINT OF PUTTING IT IN THE FIXER ARM RATHER THAN THE SHARED BODY: a lane opening
# new work and a reviewer grading a diff are NOT given a deletion licence. If this block leaks into the
# lane section, "delete the test" becomes the default answer to any red, which is the opposite defect.
for other in lane reviewer; do
  bash "$GATE" --section "$other" > "$TMP/section-$other-scope.txt" 2>/dev/null
  ! grep -qF '## TEST SCOPE' "$TMP/section-$other-scope.txt"; ck $? "the TEST SCOPE block stays OUT of --section $other (no deletion licence for work that is not a fix)"
done
# …and the block did not cost the section its admission (the §A loop already ran --check on this same
# role; this re-runs it HERE so a failure names the block rather than the loop).
bash "$GATE" --check "$FIX_SEC" fixer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "the fixer section with the block still PASSES --check fixer (the gate cannot refuse its own advice) (got $rc)"

echo
echo "§E the census — every DECLARED dispatch path still carries its gate call"
# ⛔ A DECLARED REGISTRY, NOT A MEMBERSHIP EQUALITY (#4336 Part A, PIN row 1, executed 2026-12-09).
# This section used to compute `found` — every file under `scripts/` + `templates/` + root `AGENTS.md`
# that MENTIONS `brief-gate.sh` — and assert it EQUAL to a constant string of paths. That was a content
# pin, not a product assertion: adding a TEST that names the gate reddened it with `ADDED: …`, which is
# not a defect of any product behaviour. It had already reddened for `fix-one-brief.test.sh`, and the
# constant had drifted to 51 entries while the prose around it still called it 47 — a quoted count that
# was wrong at the head it shipped on.
# The INTENT ("a new dispatch path must declare itself") is a PERMISSION question, and a path string
# cannot stand in for it. The assertion that can be made about the product is the other direction and it
# is what runs now: a DECLARED path cannot silently lose its gate call, a declaration cannot name a file
# that is gone, and the registry cannot rot into a bare name list. The declaration lives in
# `brief-gate-census.tsv` next to this file, one row per member, with its role and its reason.
CENSUS="$HERE/brief-gate-census.tsv"
[ -s "$CENSUS" ]; ck $? "the declared registry exists and is non-empty ($(basename "$CENSUS"))"
declared=0; dispatchers=0; needled=0; reasonless=0; dashdispatchers=0
missing=(); gone=(); badrole=()
while IFS=$'\t' read -r path role needle reason; do
  case "$path" in ''|'#'*) continue ;; esac
  declared=$((declared+1))
  [ -f "$ROOT/$path" ] || missing+=("$path")
  case "$role" in
    dispatcher) dispatchers=$((dispatchers+1)); [ "$needle" = "-" ] && dashdispatchers=$((dashdispatchers+1)) ;;
    module|referencer) ;;
    *) badrole+=("$path:$role") ;;
  esac
  [ -n "$needle" ] || badrole+=("$path:<no-needle-column>")
  [ -n "$reason" ] || reasonless=$((reasonless+1))
  if [ "${needle:--}" != "-" ]; then
    needled=$((needled+1))
    grep -qF -e "$needle" "$ROOT/$path" || gone+=("$path <- '$needle'")
  fi
done < "$CENSUS"
# AGGREGATED, NOT ONE ARM PER ROW: one assertion per FUNCTIONALITY (the registry is consistent with
# the tree in four ways), each naming every offender — a per-row arm would multiply this suite's size
# by the population, which is the ratchet direction `#4336` exists to reverse. The offenders are in the
# message, so an attributable red is not lost.
[ ${#missing[@]} -eq 0 ]; ck $? "every declared member exists on disk (missing: ${missing[*]:-none})"
[ ${#gone[@]} -eq 0 ]; ck $? "every declared gate call is still present — a dispatch path cannot drop its gate silently (gone: ${gone[*]:-none})"
[ ${#badrole[@]} -eq 0 ]; ck $? "every declared row carries a role of dispatcher|referencer|module and an explicit needle (bad: ${badrole[*]:-none})"
[ "$reasonless" -eq 0 ]; ck $? "every declared row says WHAT it is (a name list with no reasons is the thing this census exists to prevent) (unexplained: $reasonless)"
# Floors, not equalities (a count is a drift the moment the population moves — `check-single-source.sh`
# warns about exactly that). Non-vacuity: a registry trimmed to one row, or one that declares only
# referencers, reads green while asserting nothing about dispatch.
[ "$declared" -ge 40 ]; ck $? "…the registry declares the whole population, not a token row (declared: $declared)"
[ "$dispatchers" -ge 8 ]; ck $? "…including the DISPATCH paths — a census of referencers with no dispatchers is inert (dispatchers: $dispatchers)"
[ "$needled" -ge 8 ]; ck $? "…and their gate calls are pinned by needle, not merely named (needled: $needled)"
# ⛔ AND A DISPATCHER ROW'S NEEDLE IS THE WHOLE POINT, SO IT CANNOT BE `-` (review P1). Without this,
# every dispatcher needle could be changed to `-` and the suite would read GREEN: the aggregate floors
# are satisfiable by referencer needles alone (21 needled rows, 11 of them referencers), and the other
# 30 of the 51 rows use `-`, so the next author adding a dispatcher copies that pattern and ships a row
# that pins nothing. The registry's own header states the rule; this asserts it. (Counts are measured,
# not asserted: `awk -F'\t' '$3=="-"' brief-gate-census.tsv | wc -l` -> 30. The suite prints the three
# live tallies in its own arm messages — declared/dispatchers/needled — so a drifted integer here is
# not a claim anyone has to trust.)
[ "$dashdispatchers" -eq 0 ]; ck $? "…and NOT ONE dispatcher row is declared without a needle — a dispatcher declared 'MUST carry a needle' and pinned by nothing is the pin this section exists to delete (needle-less dispatchers: $dashdispatchers)"


# ── §E #4386 — THE CELL RECEIVER MUST NOT RE-IMPLEMENT THE BRIEF GATE ────────────────────────────
# The cloud-cell dispatch receiver (`cell-dispatch-recv.sh`) transfers and verifies a BRIEF, and the
# obvious shortcut is to call this gate on the cell before launching. That would be a SECOND polity for
# one question: `nonblocking-dispatch.sh` already runs the gate downstream (17 checks, the WIP/CLAIM
# block, the role rules), and a receiver-side copy would drift from it silently — the same defect the
# `agent-infra#2258` brief-gate dispatch contract records, one file over. So the receiver and its suite
# must name the gate NOWHERE: not in code, not in a comment, not in an assertion message.
#
# ⛔ ASSERTED ON BOTH FILES, because a mention in the SUITE is how the next author learns the pattern.
# ⛔ AND THE ARM IS NON-VACUOUS: it also asserts the files EXIST, so a renamed receiver turns this red
# instead of vacuously green.
for _recv_f in cell-dispatch-recv.sh cell-dispatch-recv.test.sh; do
  _recv_p="$HERE/$_recv_f"
  if [ -f "$_recv_p" ]; then
    grep -c 'brief-gate' "$_recv_p" >/dev/null 2>&1
    # ⛔ `grep -c` PRINTS the count and exits 1 on zero matches — so it must be `|| true`, never
    # `|| printf '0'` (which would append a second zero and make a clean file read as "00").
    if [ "$(grep -c 'brief-gate' "$_recv_p" 2>/dev/null || true)" = "0" ]; then rc=0; else rc=1; fi
    ck $rc "§E $_recv_f does not re-implement the brief gate (zero mentions — one polity for one question)"
  else
    bad "§E $_recv_f is ABSENT, so this arm would have been vacuously green — a renamed receiver must red here"
  fi
done


# ── §L (#4350) AX #10183: LEGIBLE FORM IS NORMALISED, BEHAVIOURAL ABSENCE IS STILL REFUSED ────────
# ⛔ WHY THIS IS ONE COARSE SECTION AND NOT FIFTY MICRO-TESTS. Owner ruling, 2026-12-03: a test asserts
# an OUTPUT or a FUNCTIONALITY, the code is the design, and "10 overly granular tests are worse than 1
# bigger test". So each arm below asserts one BEHAVIOUR of the normaliser — admitted-and-silent,
# admitted-and-echoed, refused, cross-checked, recorded — over a fixture that exercises many spellings
# at once, rather than one arm per spelling. What is deliberately NOT asserted: which label rule fired
# for which delimiter (a design detail), or the byte layout of a normalisation record.
echo
echo "§L (#4350) the normaliser — legible form is healed, behavioural absence is still refused"
# ⛔ THE FIXTURE IS HERMETIC: the cross-check reads `refs/wip/*` from `$HW/work`, a REAL LOCAL BARE
# REPOSITORY built in §H, so no arm here touches the network or a live origin. `env -u REPO -u
# CLAIM_REPO` stops an ambient variable from re-pointing the measurement at the caller's checkout —
# a fixture that inherits ambient env cannot make a claim about isolation (§D's own lesson).
L_REPO="$HW/work"
l_gate() { env -u REPO -u CLAIM_REPO bash "$GATE" "$@"; }

# ── L1: THE SIX MEASURED #4350 SHAPES ARE ADMITTED ON THE FIRST PASS ────────────────────────────
# One fixture carries EVERY pure form re-spelling at once: all seven delimiters, bullet and bold and
# backtick wrapping, wrapped continuations, a column-0 `#2866` continuation in BOTH sections, and the
# canonical `RUNG: 2 — web_search model="sonar"` form (which names digit AND tool, so it must be
# admitted with NO echo at all — the double-echo regression).
L_SILENT="$TMP/L-silent.txt"
{ printf '## RESEARCH FIRST — before you decide anything\n'
  printf '**INTERNAL** — the tracker already holds the root, see\n'
  printf '#2866 and the comment thread that corrects it\n'
  printf '`EXTERNAL` -> vendor specs; the RFC settles it\n'
  printf 'COMPARABLES => comparable gates do the same thing\n'
  printf 'RUNG: 2 — web_search model="sonar"\n'
  printf 'CONTRADICTION TEST: no recorded decision reaches this work\n'
  printf '\n## PREVIOUS WORK — did someone start this?\n'
  printf 'CLAIM — unclaimed\n'
  printf 'WIP -> issue-99999 -> none (measured: git ls-remote refs/wip/* at 2026-12-11)\n'
  printf 'BRANCH%s: none\n' "$(printf '\t')"
  printf 'WORKTREE — /tmp/wt-1 -> clean (a SLOT number, never an issue key)\n'
  printf 'PRIOR - no previous attempt, see\n'
  printf '#2866 for the earlier thread\n'; } > "$L_SILENT"
cp "$L_SILENT" "$TMP/L-silent.orig"
out="$(l_gate --check "$L_SILENT" lane 0 "$L_REPO" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1) the SIX measured #4350 shapes are ADMITTED in one pass — every delimiter, bullet/bold/backtick wrapping, wrapped continuations, and a column-0 '#2866' that is NOT a heading (got $rc)"
[ -z "$out" ]; ck $? "(L1b) …and the run is SILENT: pure form re-spelling supplies no meaning, so AX #10183 §1 says nothing is printed (stderr was: $(printf '%q' "$out"))"
cmp -s "$L_SILENT" "$TMP/L-silent.orig"; ck $? "(L1c) …and the brief file is BYTE-IDENTICAL afterwards — the healing is in memory, never a rewrite under the author (a brief is never rewritten by its validator)"
l_gate --check - lane 0 "$L_REPO" < "$L_SILENT" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1d) …and STDIN gives the SAME verdict, because the pane-order carriers have no file to rewrite (got $rc)"

# THE REVIEWER SHAPE: the same `#2866` continuation inside `## MUTATION ATTRIBUTION`, plus a
# separator-normalised exemption — the two places the column-0 heading bug also bit.
L_REV="$TMP/L-reviewer.txt"
{ bash "$GATE" --section reviewer 7
  printf '\n## MUTATION ATTRIBUTION\n'
  printf 'NO NEW ASSERTIONS — docs-only: the diff touches docs/ops and adds no assertion, see\n'
  printf '#2866 for the same exemption used before\n'; } > "$L_REV"
l_gate --check "$L_REV" reviewer 7 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1e) a reviewer brief with a '#2866' continuation inside MUTATION ATTRIBUTION and a '—'-separated exemption is ADMITTED (the refactor bit the same shape in §3442's parser) (got $rc)"

# THE ECHOED HALF: meaning the gate SUPPLIED or INFERRED is reported on stderr, never silent.
L_ECHO="$TMP/L-echo-rung.txt"
# ⛔ THE FIXTURE CARRIES NO DIGIT ANYWHERE: `1`, `2` or `3` anywhere in the value is a canonical rung
# decision and is (correctly) SILENT, so a helper that counted the digit would prove nothing.
sed 's|^RUNG:.*|RUNG — web_fetch on the vendor RFC|' "$CANON" > "$L_ECHO"
out="$(l_gate --check "$L_ECHO" lane 0 "$L_REPO" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1f) a RUNG line naming only a TOOL is ADMITTED (got $rc)"
grep -q 'brief-gate: normalised RUNG -> rung 3 (web_fetch)' <<<"$out"; ck $? "(L1g) …and the supplied meaning is ECHOED, naming the rung it supplied — the AX #10183 §1 contract, in its own words"
L_ECHO2="$TMP/L-echo-wip.txt"
sed 's|^WIP:.*|WIP:       none for issue-99999|' "$CANON" > "$L_ECHO2"
out="$(l_gate --check "$L_ECHO2" lane 0 "$L_REPO" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1h) 'WIP: none for issue-99999' — the key is NOT at position 0 — is ADMITTED (#4350 attempt 5) (got $rc)"
grep -q 'brief-gate: normalised WIP key issue-99999' <<<"$out"; ck $? "(L1i) …and the key it found is echoed, so the author can see WHAT was cross-checked"
sed 's|^WIP:.*|WIP:       none for #99999|' "$CANON" > "$TMP/L-echo-hash.txt"
l_gate --check "$TMP/L-echo-hash.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1j) …and a bare '#N' in the WIP value keys the claim too — the natural spelling, now legible (got $rc)"
L_CTX="$TMP/L-echo-context.txt"
sed -e 's|^WIP:.*|WIP:       none for this branch.|' \
    -e 's|^BRANCH:.*|BRANCH:    fix/99999-test -> none yet, unreviewed|' \
    -e 's|^WORKTREE:.*|WORKTREE:  /tmp/wt-1 -> clean (a SLOT number)|' "$CANON" > "$L_CTX"
out="$(l_gate --check "$L_CTX" lane 0 "$L_REPO" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L1k) 'WIP: none for this branch.' with exactly ONE structured key in BRANCH (and a SLOT-shaped worktree path) is ADMITTED — the single-key inference (#4350 attempt 5) (got $rc)"
grep -q 'brief-gate: normalised WIP key issue-99999 inferred' <<<"$out"; ck $? "(L1l) …and the INFERRED key is echoed as inferred, naming its source, so a guess the gate made is never invisible"

# ── L2: BEHAVIOURAL ABSENCE AND AMBIGUITY STAY FAIL-CLOSED (exit 80) ────────────────────────────
# Every arm here is the OTHER side of L1: the healing must never turn a missing FACT into a pass.
l_refuse() { # l_refuse <label> <sed-expr> [extra-line]
  local label="$1" expr="$2" extra="${3:-}" f="$TMP/L-r-$1.txt"
  sed "$expr" "$CANON" > "$f"
  [ -z "$extra" ] || printf '%s\n' "$extra" >> "$f"
  l_gate --check "$f" lane 0 "$L_REPO" >/dev/null 2>&1; local rc=$?
  [ "$rc" -eq 80 ]; ck $? "(L2) $label is still REFUSED at 80 (got $rc)"
}
l_refuse rung-exa       's|^RUNG:.*|RUNG: 2 — exa (uninstalled)|'
l_refuse rung-exa-only  's|^RUNG:.*|RUNG: exa|'
l_refuse rung-bare      's|^RUNG:.*|RUNG: 2|'
l_refuse rung-sonarwrap 's|^RUNG:.*|RUNG: my-sonar-wrapper|'
l_refuse rung-nottaken  's|^RUNG:.*|RUNG: not taken|'
# ⛔ …AND THE NEGATION IS STILL A NEGATION WHEN A TOOL IS NAMED. Measured on the pre-fix head:
# `RUNG: not taken — web_search would not load` was ADMITTED and ECHOED as
# `normalised RUNG -> rung 2 (web_search)` — the gate asserting the opposite of what the author wrote.
l_refuse rung-negated-tool 's|^RUNG:.*|RUNG: not taken — web_search would not load|'
# ⛔ …BUT A COMPLETE DECLARATION IS NEVER OVERRIDDEN BY AN ASIDE (fresh-context review cycle 2, P2 —
# measured). The negation guard runs AFTER the digit+tool arm for exactly these three carriers, each of
# which the pre-fix head REFUSED: this file's own licence to mention `exa` solely to prohibit it, the
# sentence the canonical block instructs an author to write, and a plain quantifier.
for l_rung_ok in '2 — web_search model="sonar"; not used: exa' \
                 '3 — web_fetch (rung 2 not used: web_search would not load)' \
                 '2 — web_search model="sonar"; none of the sources was authoritative'; do
  sed "s|^RUNG:.*|RUNG: $l_rung_ok|" "$CANON" > "$TMP/L-rung-ok.txt"
  l_gate --check "$TMP/L-rung-ok.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ]; ck $? "(L2-ok) a COMPLETE rung line is admitted even with an aside: '$l_rung_ok' (got $rc)"
done
# ⛔ AND THE NEGATION REFUSAL SURVIVES ITS OWN DECORATION (fresh-context review cycle 3, P3 — measured).
# A `^[ \t*_`]*` anchor let `(not taken)`, `— not taken`, `"not taken"`, `[not taken]`, `~~not taken~~`
# and `not_taken` fall through to the tool-inference arm, which then ECHOED the rung the author had
# explicitly said they did not take — the defect cycle 1 fixed, one character away.
for l_neg in 'not taken — web_search would not load' \
             '(not taken) — web_search would not load' \
             '— not taken — web_search would not load' \
             '"not taken" — web_search would not load' \
             '~~not taken~~ — web_search would not load' \
             'not_taken — web_search would not load'; do
  sed "s|^RUNG:.*|RUNG: $l_neg|" "$CANON" > "$TMP/L-neg.txt"
  out="$(l_gate --check "$TMP/L-neg.txt" lane 0 "$L_REPO" 2>&1)"; rc=$?
  [ "$rc" -eq 80 ]; ck $? "(L2-neg) a decorated NEGATION is still a negation: '$l_neg' (got $rc)"
  grep -q 'normalised RUNG' <<<"$out"; rc=$?
  [ "$rc" -ne 0 ]; ck $? "(L2-neg) …and it is never ECHOED as a rung the author did not take ('$l_neg')"
done
# ⛔ THE SONAR ARM'S OWN NEGATION (drainer review, 2026-12-13 — measured). Every `L2-neg` arm above
# negates `web_search`, which the TOOL arm reads; the `sonar` arm is a SEPARATE recogniser, so with its
# guard reverted (`if (_open_mention(...))` → `if (1)`) this suite stayed GREEN while `RUNG: exa only —
# sonar is not installed` was admitted and echoed as the one tool the author had just said was
# unavailable. The mutation that reverts the fix must redden a row that NAMES this behaviour, or the
# fix is unpinned (#3442).
l_refuse rung-neg-sonar 's|^RUNG:.*|RUNG: exa only — sonar is not installed|'
{ sed 's|^RUNG:.*|RUNG: exa only — sonar is not installed|' "$CANON"; } > "$TMP/L-r-neg-sonar.txt"
out="$(l_gate --check "$TMP/L-r-neg-sonar.txt" lane 0 "$L_REPO" 2>&1)"
grep -q 'normalised RUNG' <<<"$out"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(L2-sonar) …and a NEGATED sonar mention is never ECHOED as the rung the author said they did not have"
# ⛔ A BLANK REQUIRED FIELD MUST NOT SWALLOW THE NEXT LINE, WHATEVER ITS CASE (drainer review,
# 2026-12-13 — measured). The structural stopper above is ALL-CAPS-only, so blank `EXTERNAL:` followed
# by `ToDo: …` absorbed that label as a CONTINUATION and harvested it as the value — admitted 0, where
# `main` refuses 80 — while the byte-identical brief with `TODO:` was refused here too: the verdict
# turned on the capitalisation of an unrelated word. Reverting that stopper left the whole suite green,
# so this arm is what pins it.
# ⛔ THE FIELD MUST BE GENUINELY EMPTY, AND THE FIRST VERSION OF THIS ARM WAS VACUOUS (measured: with the
# stopper reverted it stayed GREEN). Blanking `EXTERNAL:` on the canonical block leaves that label's own
# 4-column continuation lines in place, so the value was never empty and the case never reached the
# stopper — the arm measured a different refusal. Hence the value here is a single empty label with no
# continuation, built explicitly rather than sed-ed.
printf '## RESEARCH FIRST\nINTERNAL: read the diff at the head.\nEXTERNAL:\nToDo: I will look this up later\nRUNG: 2 — web_search model="sonar"\nCONTRADICTION TEST: no recorded decision reaches this work.\n\n%s\n' "$PW_FIXTURE" > "$TMP/L-r-blank-todo.txt"
l_gate --check "$TMP/L-r-blank-todo.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2-blank) a blank EXTERNAL that is followed by a mixed-case label is REFUSED at 80, not harvested (got $rc)"
# …and the ALL-CAPS spelling of the same carrier is refused too, so the two spellings cannot disagree.
printf '## RESEARCH FIRST\nINTERNAL: read the diff at the head.\nEXTERNAL:\nTODO: I will look this up later\nRUNG: 2 — web_search model="sonar"\nCONTRADICTION TEST: no recorded decision reaches this work.\n\n%s\n' "$PW_FIXTURE" > "$TMP/L-r-blank-TODO.txt"
l_gate --check "$TMP/L-r-blank-TODO.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2-blank) …and the ALL-CAPS spelling is refused identically, so the verdict never turns on capitalisation (got $rc)"
# ⛔ AND A DECORATED CARRIER IS THE SAME CASE (drainer review cycle 3, D4 — measured). The guard keys on
# the VALUE being empty, not on the shape of the next line, so a bullet, a numbered marker or bold
# wrapping cannot launder the blank field either. Pinned because the undecorated arms above would stay
# green if the guard were ever re-implemented as a shape test on the carrier line.
printf '## RESEARCH FIRST\nINTERNAL: read the diff at the head.\nEXTERNAL:\n- ToDo: I will look this up later\nRUNG: 2 — web_search model="sonar"\nCONTRADICTION TEST: no recorded decision reaches this work.\n\n%s\n' "$PW_FIXTURE" > "$TMP/L-r-blank-dec.txt"
l_gate --check "$TMP/L-r-blank-dec.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2-blank) …and a BULLET-decorated carrier cannot launder the blank field (got $rc)"
l_refuse rung-cont      's|^RUNG:.*|RUNG: 2 — exa|' 'NOTE: web_search unavailable'
l_refuse wip-nokey      's|^WIP:.*|WIP: none for this branch.|'
l_refuse wip-two-ctx    's|^CLAIM:.*|CLAIM: refs/claims/issue-4242 -> holder:1, lease_until later|;s|^WIP:.*|WIP: none for this branch.|;s|^BRANCH:.*|BRANCH: fix/99999-x|'
# ⛔ TWO KEYS *INSIDE* THE VALUE, WITH A VALID CONTEXT KEY PRESENT. The first version of this arm used
# the canonical `BRANCH: fix/<N> …` slot, which yields NO context key — so it passed at 80 for the
# WRONG REASON (`nctx=0` instead of `nkeys=2`) and could not see the defect it was named for. Measured
# on the pre-fix head: this exact fixture was ADMITTED at rc 0 with `inferred issue-99999`, because
# `nkeys=2` fell into the same branch as `nkeys=0` and the value's own keys were DROPPED.
{ sed 's|^WIP:.*|WIP:       none for issue-4242 and issue-99999|;s|^BRANCH:.*|BRANCH:    fix/99999-x -> none|' "$CANON"; } > "$TMP/L-r-wip-two-inline.txt"
l_gate --check "$TMP/L-r-wip-two-inline.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2) two CONFLICTING keys inside one WIP value are REFUSED even when CLAIM/BRANCH name a single resolvable key — the gate does not prefer its own guess over the key the author wrote (got $rc)"
# ⛔ AND THE SAME RULE ON THE SPELLING EVERY BRIEF ACTUALLY USES (fresh-context review cycle 2, P2 —
# measured). The cardinality test used to live only in the zero-key branch, so
# `issue-99999 -> none, and #4242 too` was ADMITTED while `none for #4242 and #99999` was refused.
sed 's|^WIP:.*|WIP:       issue-99999 -> none, and #4242 too|' "$CANON" > "$TMP/L-r-wip-two-pos0.txt"
l_gate --check "$TMP/L-r-wip-two-pos0.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2) …and the SAME two keys are refused when the value LEADS with one of them — the rule does not depend on where the first key sits (got $rc)"
# ⛔ THE CANONICAL SLOT MUST NOT SWALLOW A KEY THE VALUE REALLY CARRIES (fresh-context review cycle 2, P1
# — measured). `issue-<N> -> none for #4242` was admitted at rc 0 with the parser's own extracted key
# dropped, while the keyless spelling of the same claim was refused.
sed 's|^WIP:.*|WIP:       issue-<N> -> none for #4242 (measured: git ls-remote refs/wip)|' "$CANON" > "$TMP/L-r-slot-key.txt"
l_gate --check "$TMP/L-r-slot-key.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2) a slot-shaped WIP line whose VALUE names an issue is cross-checked, not swallowed as the unfilled slot (got $rc)"
l_refuse wip-pr-lane    's|^WIP:.*|WIP: none for pr-4242|'
# ⛔ THE UNIT IS BUILT, NOT SED-ED: `--section reviewer` already shows the exemption as a 4-column code
# block, so a `s/^NO NEW ASSERTIONS:` over it matches nothing and the arm would be vacuous (measured —
# the first version of this row was green on the shipped file). A LIVE COLUMN-0 exemption is added and
# then INDENTED, which is the paste-back the indented-form rule exists to catch.
# ⛔ THE BASE IS `--section lane`, WHICH CARRIES NO MUTATION BLOCK. Building on `--section reviewer`
# would inherit its WORKED TABLE, which satisfies the contract on its own and makes both arms measure
# the table rather than the exemption (measured — the control and the indented row were both 0).
# ⛔ AND THE ROUND IS 0: the mutation contract is round-independent, while a round-7 grade also demands
# a `COMPARABLES:` line a lane section does not carry — that refusal would mask the one under test.
{ bash "$GATE" --section lane; printf '\n## MUTATION ATTRIBUTION\nNO NEW ASSERTIONS: docs-only\n'; } > "$TMP/L-mut-live.txt"
l_gate --check "$TMP/L-mut-live.txt" reviewer 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L2-ctl) CONTROL: a COLUMN-0 'NO NEW ASSERTIONS: docs-only' exempts the artifact (got $rc)"
{ bash "$GATE" --section lane; printf '\n## MUTATION ATTRIBUTION\n    NO NEW ASSERTIONS: docs-only\n'; } > "$TMP/L-mut-ind.txt"
l_gate --check "$TMP/L-mut-ind.txt" reviewer 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2) an INDENTED 'NO NEW ASSERTIONS' is a QUOTED code block and exempts nothing — it is still REFUSED at 80 (got $rc)"
# ⛔ A CR-ONLY FIELD IS EMPTY, NOT SATISFIED. `INTERNAL:<CR>` used to read as a non-empty value because
# the parser stripped only spaces and tabs; the value reader now strips the CR too, so the field is what
# it always was: absent. (`(H51d)` is the one deliberate carve-out, where the CR IS the carrier.)
sed 's|^INTERNAL:.*|INTERNAL:\r|' "$CANON" > "$TMP/L-cr-internal.txt"
l_gate --check "$TMP/L-cr-internal.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L2b) a CR-only INTERNAL field is REFUSED — a carriage return is not content (got $rc)"
# …and a CRLF BRIEF still closes its fences and still passes: the fence closer tolerates the CR that
# every line of a Windows-authored brief carries.
sed 's/$/\r/' "$CANON" > "$TMP/L-crlf.txt"
l_gate --check "$TMP/L-crlf.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L2c) …while a whole CRLF brief is ADMITTED — a trailing CR is whitespace, not a broken label (got $rc)"
# A `pr-` key is the FIXER's (and the reviewer's), and that role boundary survives the new key forms.
l_gate --check "$TMP/L-r-wip-pr-lane.txt" fixer 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L2d) …and the SAME brief is ADMITTED for a FIXER, so the refusal is the role boundary and not a blanket ban (got $rc)"

# ── L3: THE CROSS-CHECK BITES ON EVERY NORMALIZED SPELLING (zero RFC 9413 parser-split) ─────────
# The defect class #3484/#3621 measured twice: a spelling the SHAPE parser accepts while the READER
# stays silent, so a claim of absence is admitted unchecked. One loop over every spelling the
# normaliser now accepts: each must be CONTRADICTED by the live `refs/wip/issue-4242-first-attempt`
# ref in `$HW/work`, on BOTH verbs (`--missing` prints the token; `--check` refuses at 80).
L_FORMS=0
l_form() { # l_form <label> <replacement WIP value>
  local label="$1" val="$2" f="$TMP/L-form-$$-$L_FORMS.txt"
  L_FORMS=$((L_FORMS + 1))
  sed "s|^WIP:.*|WIP:       $val|" "$CANON" > "$f"
  local m; m="$(l_gate --missing "$f" lane 0 "$L_REPO" 2>/dev/null)"
  grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$m"
  local tk=$?
  l_gate --check "$f" lane 0 "$L_REPO" >/dev/null 2>&1
  local rc=$?
  [ "$tk" -eq 0 ] && [ "$rc" -eq 80 ]
  ck $? "(L3) the '$label' spelling is still MEASURED — contradicted by the live ref (got check rc=$rc, token=$(grep -c 'CONTRADICTED' <<<"$m"))"
}
l_form 'plain arrow'        'issue-4242 -> none (measured: git ls-remote refs/wip/* at 2026-12-11)'
l_form 'em dash'            'issue-4242 — none'
l_form 'spaced hyphen'      'issue-4242 - none'
l_form 'bold wrapped'       '**issue-4242 -> none**'
l_form 'bare hash'          'none for #4242'
l_form 'issue word'         'none for issue-4242'
l_form 'bracket key'        'issue-<4242> -> none'
l_form 'glob is not a ref'  'issue-4242 -> refs/wip/* is empty'
l_form 'arrow inside note'  'issue-4242 — none (see -> refs/wip/issue-4242-first-attempt)'
l_form 'bracket with colon' 'issue-<see: 4242> -> none'
# Wrapped continuation: the `#4242` sits on the SECOND line, which is exactly the #2866 carrier.
printf 'x\n' >/dev/null
# ⛔ THE CONTINUATION MUST FOLLOW THE `WIP:` LINE, NOT THE FILE'S END. Appending it to the end of the
# canonical block makes it a continuation of `PRIOR:` — measured: the key landed in the wrong label and
# the arm reported "not measured" while proving nothing about wrapping.
f="$TMP/L-form-wrap.txt"
sed 's|^WIP:.*|WIP:       none for|' "$CANON" \
  | awk '{ print } /^WIP:/ { print "#4242 (the issue this brief is about)" }' > "$f"
m="$(l_gate --missing "$f" lane 0 "$L_REPO" 2>/dev/null)"
grep -q 'PREVIOUS-WORK-WIP-CONTRADICTED' <<<"$m"; ck $? "(L3b) …and a key on a WRAPPED CONTINUATION line (the '#2866' carrier) is found and measured too"
l_gate --check "$f" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L3c) …so the wrapped absence claim is refused (got $rc)"
# …and the MIRROR: the same spellings that NAME the ref must be admitted, or the check is a ban.
l_admit() { # l_admit <label> <WIP value>
  local label="$1" val="$2" f="$TMP/L-ok-$$-$L_FORMS.txt"
  L_FORMS=$((L_FORMS + 1))
  sed "s|^WIP:.*|WIP:       $val|" "$CANON" > "$f"
  l_gate --check "$f" lane 0 "$L_REPO" >/dev/null 2>&1; local rc=$?
  [ "$rc" -eq 0 ]; ck $? "(L3d) the mirror: the '$label' spelling NAMES the ref and is ADMITTED (a check that refused every form would be a ban) (got $rc)"
}
l_admit 'plain arrow'   'issue-4242 -> refs/wip/issue-4242-first-attempt @ 111111111111'
l_admit 'em dash'       'issue-4242 — refs/wip/issue-4242-first-attempt'
l_admit 'embedded prose' 'continuing refs/wip/issue-4242-first-attempt (no other refs)'
# ⛔ A WRAPPER THAT CLOSES ON A *CONTINUATION* LINE MUST NOT TURN A NAMED REF INTO A GLOB. The value the
# cross-check reads is the UNDRESSED one, so `**issue-4242 ->` + `refs/wip/issue-4242-first-attempt**`
# is a NAMED ref; on the pre-fix head the trailing `**` reached the claim, the token looked like a glob,
# and an honest brief was refused for contradicting the very snapshot it pasted (a FALSE BLOCK).
# ⛔ THE CLOSING WRAPPER MUST LAND ON THE `WIP:` CONTINUATION — appending it to the END of the file makes
# it a `PRIOR:` continuation and the arm then measures nothing (the same mistake the wrapped-key arm
# made above; measured, and fixed the same way).
sed 's|^WIP:.*|WIP:       **issue-4242 ->|' "$CANON" \
  | awk '{ print } /^WIP:/ { print "refs/wip/issue-4242-first-attempt**" }' > "$TMP/L-decor-named.txt"
l_gate --check "$TMP/L-decor-named.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L3d) …and a wrapper closing on a CONTINUATION line does not turn the named ref into a glob (the cross-check reads the undressed value) (got $rc)"
{ sed 's|^WIP:.*|WIP:       **issue-4242 -> none**|' "$CANON"; } > "$TMP/L-decor-none.txt"
l_gate --check "$TMP/L-decor-none.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L3d-b) …while the MIRROR decorated ABSENCE claim is still measured and contradicted (the fix does not open a hole) (got $rc)"
# ⛔ A WRAPPER AROUND THE REF ITSELF, INSIDE one line (fresh-context review cycle 2, P3 — measured):
# `issue-4242 -> **refs/wip/<slug>** (read it, superseded)` was REFUSED for contradicting the snapshot it
# named, because the closing `**` reached the ref token and looked like a glob.
sed 's|^WIP:.*|WIP:       issue-4242 -> **refs/wip/issue-4242-first-attempt** (read it, superseded)|' "$CANON" > "$TMP/L-decor-inline.txt"
l_gate --check "$TMP/L-decor-inline.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L3d) …and a wrapper around the REF TOKEN ITSELF does not turn it into a glob (got $rc)"
# ⛔ AND A NAMED REF THAT BELONGS TO A DIFFERENT ISSUE IS NOT A NAMED REF (cycle 2, P2 — measured): the
# position-0 arm accepted ANY concrete `refs/wip/<slug>`, while the embedded arm already required the
# issue to be one of its segments. §H's fixture holds `refs/wip/fix-4243-other-work`, so this arm asks
# 4242 to be satisfied by a 4243 snapshot.
sed 's|^WIP:.*|WIP:       issue-4242 -> refs/wip/fix-4243-other-work @ 111111111111|' "$CANON" > "$TMP/L-foreign-ref.txt"
l_gate --check "$TMP/L-foreign-ref.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L3f) a ref belonging to ANOTHER issue does not switch the check off — one ownership test, both spellings (got $rc)"
# ⛔ ONE SLUG, ONE ANSWER (fresh-context review cycle 3, P2 — measured). `refs/wip/fix/7777` is owned by
# NO issue under the published rule (`slug.split("-")`), so the OWNERSHIP TEST and the HANDOVER VERB
# must agree about it. On the cycle-2 head they disagreed: `--wip-refs 7777` said "no snapshot" while
# `_krefwip` manufactured `issue-7777` from the same slug (a slash treated as a boundary) — so the shape
# accepted a key the published rule does not own. The assertion is the AGREEMENT, not either verdict.
l_slash="$TMP/L-slashrepo"; mkdir -p "$l_slash"
git init -q --bare "$l_slash/origin.git" 2>/dev/null
git init -q "$l_slash/w" 2>/dev/null
git -C "$l_slash/w" remote add origin "$l_slash/origin.git" 2>/dev/null
l_sha="$(git -C "$l_slash/w" -c user.name=p -c user.email=p@l commit-tree "$PW_EMPTY_TREE" -m "wip: slash fixture" 2>/dev/null)"
git -C "$l_slash/w" push -q origin "$l_sha:refs/wip/fix/7777" 2>/dev/null
sed 's|^WIP:.*|WIP:       issue-7777 -> refs/wip/fix/7777|' "$CANON" > "$TMP/L-slash.txt"
l_verb="$(l_gate --wip-refs 7777 "$l_slash/w" 2>/dev/null)"
l_key="$(l_gate --missing "$TMP/L-slash.txt" lane 0 "$l_slash/w" 2>/dev/null | grep -c 'CONTRADICTED' || true)"
if [ -z "$l_verb" ] && [ "${l_key:-0}" = "0" ]; then rc=0; else rc=1; fi
ck $rc "(L3h) the OWNERSHIP TEST and the HANDOVER VERB agree on a slash slug: neither claims refs/wip/fix/7777 for issue 7777 (verb='${l_verb}' token=$l_key)"
# ⛔ …and the `pr-` carrier is not exempt from the ambiguity rule either (review cycle 3, P2 — measured):
# `pr-4242 -> none, and #99999 and #99998` carries TWO issue keys and must refuse, while a fixer's
# legitimate `pr-<N> -> none, issue-<M>` (ONE issue key — a different KIND, not an ambiguity) is admitted.
sed 's|^WIP:.*|WIP:       pr-4242 -> none, and #99999 and #99998 too|' "$TMP/section-fixer.txt" > "$TMP/L-pr-two.txt"
l_gate --check "$TMP/L-pr-two.txt" fixer 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L3i) two distinct ISSUE keys in a fixer's pr-keyed WIP value are REFUSED — the ambiguity rule is not carrier-specific (got $rc)"
sed 's|^WIP:.*|WIP:       pr-4242 -> none, issue-99999|' "$TMP/section-fixer.txt" > "$TMP/L-pr-one.txt"
l_gate --check "$TMP/L-pr-one.txt" fixer 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L3j) …while ONE issue key beside the pr key is the legitimate fixer form and is admitted (got $rc)"
# ⛔ THE GATE MUST NEVER ABORT UNDER `set -u` (fresh-context review cycle 3 — measured). An uninitialised
# local inside the cross-check made `--missing` die with `unbound variable` and `--check` return 0: the
# abort happened inside a command substitution, and its EMPTY output read as "no tokens missing".
l_u=0
for l_f in "$TMP/L-r-slot-key.txt" "$TMP/L-foreign-ref.txt" "$TMP/L-decor-inline.txt" "$TMP/L-r-wip-two-pos0.txt"; do
  l_e="$(l_gate --missing "$l_f" lane 0 "$L_REPO" 2>&1 >/dev/null)"
  case "$l_e" in *'unbound variable'*) l_u=$((l_u + 1)) ;; esac
  l_gate --check "$l_f" lane 0 "$L_REPO" 2>&1 | grep -q 'unbound variable' && l_u=$((l_u + 1))
done
[ "$l_u" -eq 0 ]; ck $? "(L3g) the cross-check never aborts under set -u on any of these carriers — an abort inside a command substitution would read as 'admitted' (unbound-variable hits: $l_u)"
# A citation that is a bare `#N` in CLAIM (never a WIP key) must not silently become one.
sed -e 's|^CLAIM:.*|CLAIM: unclaimed (#3484)|' -e 's|^WIP:.*|WIP: none for this branch.|' \
    -e 's|^BRANCH:.*|BRANCH: none|' -e 's|^WORKTREE:.*|WORKTREE: none|' "$CANON" > "$TMP/L-cite.txt"
l_gate --check "$TMP/L-cite.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L3e) a bare '#N' CITATION in CLAIM is not a work key — with no other key the WIP is unkeyed and refused, so the gate does not invent a key from prose (got $rc)"

# ── L4: THE MEASUREMENT SEAM — recorded, isolated, and unable to change a verdict ───────────────
# The seam exists so #4350 item 5 is a query. It is graded here on all four outcomes, on the REASONS a
# probe must not write, and on the two unsafe targets.
L_EV="$TMP/L-events.tsv"
: > "$L_EV"
l_rec() { BRIEF_GATE_NO_TELEMETRY=0 BRIEF_GATE_TELEMETRY_LOG="$L_EV" BRIEF_GATE_CALLER=safe-send l_gate "$@"; }
l_rec --check "$CANON" lane 0 "$L_REPO" >/dev/null 2>&1
l_rec --check "$L_SILENT" lane 0 "$L_REPO" >/dev/null 2>&1
l_rec --check "$L_ECHO2" lane 0 "$L_REPO" >/dev/null 2>&1
l_rec --check "$TMP/no-research.txt" lane 0 "$L_REPO" >/dev/null 2>&1
[ "$(wc -l < "$L_EV" | tr -d ' ')" = "4" ]; ck $? "(L4) one row per --check, and no others (got $(wc -l < "$L_EV" | tr -d ' '))"
[ "$(awk -F'\t' 'NF != 9 { n++ } END { print n + 0 }' "$L_EV")" = "0" ]; ck $? "(L4b) …every row is a well-formed 9-column TSV (no field smuggled a tab or a newline)"
for want in admitted normalized_silent normalized_echoed refused; do
  [ "$(awk -F'\t' -v w="$want" '$5 == w' "$L_EV" | wc -l | tr -d ' ')" -ge 1 ]; ck $? "(L4c) …the ledger records a '$want' outcome"
done
[ "$(awk -F'\t' '$5 == "refused" && $6 ~ /no-research/ && $8 ~ /RESEARCH-SECTION/' "$L_EV" | wc -l | tr -d ' ')" -ge 1 ]; ck $? "(L4d) …the REFUSED row carries the offending brief in corr_key AND the tokens that refused, which is what makes a refusal queryable"
[ "$(awk -F'\t' '$3 == "safe-send"' "$L_EV" | wc -l | tr -d ' ')" = "4" ]; ck $? "(L4e) …and the CALLER is on every row, so refusals are attributable to a dispatch path rather than to the gate"

# ⛔ NON-VACUOUS ISOLATION: a POSITIVE CONTROL first (a writable `$O/state` DOES receive a row), then
# each off-switch asserting ZERO additional rows. Without the control, "no rows" would pass on a seam
# that never wrote anything anywhere.
L_O="$TMP/L-iso-o"; mkdir -p "$L_O/state"
BRIEF_GATE_NO_TELEMETRY=0 BRIEF_GATE_CALLER=safe-send O="$L_O" PYTEST_CURRENT_TEST= l_gate --check "$CANON" lane 0 "$L_REPO" >/dev/null 2>&1
[ "$(wc -l < "$L_O/state/brief-gate-events.tsv" 2>/dev/null | tr -d ' ')" = "1" ]; ck $? "(L4f) POSITIVE CONTROL: a tagged dispatch writes ONE row to \$O/state/brief-gate-events.tsv"
BRIEF_GATE_NO_TELEMETRY=1 BRIEF_GATE_CALLER=safe-send O="$L_O" PYTEST_CURRENT_TEST= l_gate --check "$CANON" lane 0 "$L_REPO" >/dev/null 2>&1
BRIEF_GATE_NO_TELEMETRY=0 BRIEF_GATE_CALLER=safe-send O="$L_O" PYTEST_CURRENT_TEST=1 l_gate --check "$CANON" lane 0 "$L_REPO" >/dev/null 2>&1
BRIEF_GATE_NO_TELEMETRY=0 BRIEF_GATE_CALLER= O="$L_O" PYTEST_CURRENT_TEST= l_gate --check "$CANON" lane 0 "$L_REPO" >/dev/null 2>&1
[ "$(wc -l < "$L_O/state/brief-gate-events.tsv" 2>/dev/null | tr -d ' ')" = "1" ]; ck $? "(L4g) …and the three off-switches (BRIEF_GATE_NO_TELEMETRY=1, pytest, an untagged CLI) each write NOTHING — the probe noise stays out of the dispatch signal"
# ⛔ A SYMLINK IS REFUSED, NOT FOLLOWED: writing through one clobbers its target, and the gate must not
# be a vehicle for that. The verdict is unaffected either way — that is the whole property.
L_TGT="$TMP/L-symlink-target.txt"; : > "$L_TGT"
ln -sf "$L_TGT" "$TMP/L-symlink.tsv" 2>/dev/null
out="$(BRIEF_GATE_NO_TELEMETRY=0 BRIEF_GATE_TELEMETRY_LOG="$TMP/L-symlink.tsv" BRIEF_GATE_CALLER=safe-send l_gate --check "$CANON" lane 0 "$L_REPO" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L4h) a SYMLINKED telemetry target does not change the verdict (got $rc)"
[ ! -s "$L_TGT" ]; ck $? "(L4i) …and nothing was written through the symlink (its target is still empty)"
out="$(BRIEF_GATE_NO_TELEMETRY=0 BRIEF_GATE_TELEMETRY_LOG=/nonexistent-$$/x.tsv BRIEF_GATE_CALLER=safe-send l_gate --check "$CANON" lane 0 "$L_REPO" 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; ck $? "(L4j) …and an UNWRITABLE telemetry path does not either — a measurement seam that can refuse a dispatch is a gate wearing a thermometer (got $rc)"
grep -q 'brief-gate: normalised' <<<"$out"; rc=$?
[ "$rc" -ne 0 ]; ck $? "(L4k) …and no normalisation echo leaked onto a canonical pass either (stderr was $(printf '%q' "$out"))"
# ⛔ AND THE NAMES ARE SCRUBBED AT THE `pi` LAUNCH BOUNDARY. A child session that inherited
# `BRIEF_GATE_CALLER` would tag its OWN nested checks with its parent's identity — the one way this
# ledger can lie. Two halves, in the same shape the rest of this suite uses: the CONSTRUCT is asserted
# BEHAVIOURALLY (a child sees neither name, a shell FUNCTION named `pi` is still resolved, and the
# parent keeps its own values), and the shipped launch is asserted to USE that construct.
l_scrub="$(BRIEF_GATE_CALLER=parent BRIEF_GATE_SKIP_TELEMETRY=parent bash -c '
  pi() { printf "%s|%s|FUNC" "${BRIEF_GATE_CALLER-<unset>}" "${BRIEF_GATE_SKIP_TELEMETRY-<unset>}"; }
  ( unset BRIEF_GATE_CALLER BRIEF_GATE_SKIP_TELEMETRY; pi ); printf "|parent=%s" "${BRIEF_GATE_CALLER-<unset>}"' 2>/dev/null)"
[ "$l_scrub" = "<unset>|<unset>|FUNC|parent=parent" ]; ck $? "(L4l) the scrub construct does all three things at once — the child sees NEITHER name, a shell FUNCTION named pi is still resolved (env(1) would have bypassed it), and the parent's own environment is untouched (got '$l_scrub')"
grep -q 'unset BRIEF_GATE_CALLER BRIEF_GATE_SKIP_TELEMETRY' "$HERE/spawn-gate.sh"; ck $? "(L4m) …and the SHIPPED spawn-gate.sh launch uses that construct, so a nested pi session cannot inherit its parent's identity"

# ── L5: AN INFERRED RUNG NAMES THE TOOL THE AUTHOR DECLARED (review findings, P2 x2) ───────────
# ⛔ ONE ARM, TWO BEHAVIOURS, because they are one question: *does the echo describe the same rung the
# author's sentence does?* The measured failures were `web_fetch (web_search would not load)` and
# `web_search unavailable, used web_fetch` both echoing `rung 2 (web_search)` — the gate asserting the
# rung the author had just said they did NOT take — and `my_web_search_wrapper` being admitted as rung 2
# through an unbounded substring test. A fixed tool-order ladder and a bare substring match are the two
# designs that produce those; this pins the output instead of either design.
L_RUNG="$TMP/L-rung.txt"
l_rung_echo() { # <rung value> -> echoes the normalisation line, or '' when silent
  sed "s|^RUNG:.*|RUNG: $1|" "$L_SILENT" > "$L_RUNG"
  l_gate --check "$L_RUNG" 2>&1 | grep -o 'normalised RUNG -> [^)]*)' | head -1
}
[ "$(l_rung_echo 'web_fetch (web_search would not load)')" = 'normalised RUNG -> rung 3 (web_fetch)' ]; ck $? "(L5a) a post-negated alternative does not win the echo (got '$(l_rung_echo 'web_fetch (web_search would not load')')"
[ "$(l_rung_echo 'web_search unavailable, used web_fetch')" = 'normalised RUNG -> rung 3 (web_fetch)' ]; ck $? "(L5b) …nor one negated in the same clause (got '$(l_rung_echo 'web_search unavailable, used web_fetch')')"
[ "$(l_rung_echo 'web_fetch')" = 'normalised RUNG -> rung 3 (web_fetch)' ]; ck $? "(L5c) POSITIVE CONTROL: a plain tool name still infers, and the echo names THAT tool (got '$(l_rung_echo 'web_fetch')')"
# ⛔ THE ADMIT SIDE, WHICH IS WHY THE FIRST VERSION OF THIS RULE SHIPPED A REGRESSION (cycle-2 review, P2).
# A negation window that reads across a clause boundary attributes a NEIGHBOURING clause's negation to
# the nearest tool and then refuses the brief — four false refusals, measured. A false refusal is the
# exact disease #4350 exists to cure, so every shape below must be ADMITTED with the right rung, and
# each one differs only in HOW the negation is separated from the tool the author took.
for _v in 'web_fetch only — no other tool available' \
          'web_fetch instead of web_search' \
          'web_fetch — no API key for web_search' \
          'web_fetch (no API key for web_search)'; do
  [ "$(l_rung_echo "$_v")" = 'normalised RUNG -> rung 3 (web_fetch)' ]; ck $? "(L5f) a negation in a NEIGHBOURING clause does not suppress the declared rung — admitted: '$_v' (got '$(l_rung_echo "$_v")')"
done
# ⛔ THE POST-GAP WINDOW MUST STAY FAIL-CLOSED, AND NOTHING PINNED IT (drainer review cycle 4, P1 —
# measured). Cycle 2 moved this window one character earlier so a NEIGHBOURING clause's negation could
# not leak in; but the mention regex's trailing `([^a-z0-9_-]|$)` may CONSUME the separator, so
# `split()` then yields `""` and every post cue after `; , . | — – )` went invisible — a genuinely
# negated tool was ADMITTED (`RUNG: sonar; not available` rc 0 where main and the parent refuse at 80).
# Fail-open, category A. Cycle 3 restored the window and accepted the over-block below as category B.
# ⛔ MEASURED: re-applying the fail-open window left this suite at 643 passed, 0 failed — neither
# direction was pinned. These three rows are the pin: a post cue that follows a separator AND belongs to
# the named tool must REFUSE. Under the mutant all four red (observed 643 passed, 4 failed).
for _v in 'sonar; not available' \
          'sonar, not available' \
          'web_fetch, unavailable'; do
  sed "s|^RUNG:.*|RUNG: $_v|" "$CANON" > "$TMP/L-rung-postgap.txt"
  l_gate --check "$TMP/L-rung-postgap.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 80 ]; ck $? "(L5g2) a post cue after a clause separator that BELONGS to the named tool is REFUSED, not admitted: '$_v' (got $rc)"
done
# ⛔ AND THE ACCEPTED OVER-BLOCK IS PINNED TOO, so it is a DECISION rather than an accident. No purely
# lexical rule can tell "this cue belongs to the NEIGHBOURING tool" (`sonar; I did not use exa`) from
# "this cue belongs to THIS tool" (`sonar; not available`) — the discriminator has to know whether the
# next clause NAMES another tool, which is a separate change. Until it lands the window OVER-BLOCKS this
# spelling: fail-closed, category B, cheaper than admitting a negated tool. A future fix that admits it
# must update THIS row deliberately; it cannot happen silently.
_v='sonar; I did not use exa'
sed "s|^RUNG:.*|RUNG: $_v|" "$CANON" > "$TMP/L-rung-overblock.txt"
l_gate --check "$TMP/L-rung-overblock.txt" lane 0 "$L_REPO" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 80 ]; ck $? "(L5g3) the stated RESIDUAL is fail-closed, not fail-open: the neighbouring-tool spelling over-blocks and is REFUSED: '$_v' (got $rc); admitting it is the fix to make deliberately, not a regression to slip in"
l_gate --check <(sed 's|^RUNG:.*|RUNG: my_web_search_wrapper|' "$L_SILENT") >/dev/null 2>&1; l_rc=$?; [ "$l_rc" -eq 80 ]; ck $? "(L5d) a tool-name SUBSTRING spoof is refused, not inferred (rc=$l_rc)"
l_gate --check <(sed 's|^RUNG:.*|RUNG: not taken — web_search would not load|' "$L_SILENT") >/dev/null 2>&1; l_rc=$?; [ "$l_rc" -eq 80 ]; ck $? "(L5e) …and an all-negated value infers NOTHING rather than guessing (rc=$l_rc)"
# ⛔ L5e USED TO BE UNDISCRIMINATING (cycle-2 review, P2): its value led with a negation, so the
# PRE-EXISTING leading-negation arm answered 80 and the new rule was never exercised. This fixture has
# a clean prefix and only the per-mention rule can refuse it — every named tool is negated in its own
# clause, so the gate must decline to invent a rung.
l_rc=0; l_gate --check <(sed 's|^RUNG:.*|RUNG: web_search not available, web_fetch not available either|' "$L_SILENT") >/dev/null 2>&1; l_rc=$?; [ "$l_rc" -eq 80 ]; ck $? "(L5g) …and when EVERY clause negates its own tool, nothing is inferred and the brief is refused (rc=$l_rc; a clean prefix, so only the per-mention rule can decide this)"
# ⛔ THE TWO WAYS A HUMAN ACTUALLY WRITES “unavailable”, WHICH THE CUE LIST MISSED (P1, measured). Both
# were ADMITTED and echoed with a rung the author had explicitly ruled out: `cannot` is not `not` once
# the pre-gap regex carries a `(^|[^a-z])` anchor, and `unable` was never in the vocabulary at all. The
# echo fixture below is the worse shape — it selected the NEGATED tool over the one the author took.
# ⛔ EACH ASSERTION GOES THROUGH A REAL FILE (`$L_RUNG`), NOT A PROCESS SUBSTITUTION. The `--check <(sed …)`
# form used by the neighbouring arms is VACUOUS on a box where the gate cannot read `/dev/fd/…` — it
# answers 80 for EVERY value, including the admitted positive control, so a refusal assertion built on it
# passes without exercising the rule (measured: L5c's admitted `web_fetch` returns 80 through `<(...)`
# and echoes correctly through the file). A pin that cannot fail is not a pin.
for _v in 'cannot use web_search' \
          'unable to use web_search' \
          'web_search cannot be used'; do
  sed "s|^RUNG:.*|RUNG: $_v|" "$L_SILENT" > "$L_RUNG"
  l_gate --check "$L_RUNG" >/dev/null 2>&1; l_rc=$?; [ "$l_rc" -eq 80 ]; ck $? "(L5h) …and an ordinary “unavailable” spelling is a cue, not a rung — refused: '$_v' (rc=$l_rc)"
done
# ⛔ STATED RESIDUAL: `can't` (and the typographic `can’t`) are NOT cues — the awk program is single-quoted,
# so a literal apostrophe cannot appear in the regex. Measured: `RUNG: can't use web_search` is ADMITTED and
# echoed as `rung 2 (web_search)` on this head AND on the head before it, i.e. a PRE-EXISTING gap rather
# than a regression from the anchor change — recorded here so a later cycle fixes it deliberately instead
# of reading this arm as complete.
[ "$(l_rung_echo 'cannot reach web_search, web_fetch only')" = 'normalised RUNG -> rung 3 (web_fetch)' ]; ck $? "(L5i) …and a negated tool never WINS over the tool the author actually took (got '$(l_rung_echo 'cannot reach web_search, web_fetch only')')"

# ── L6: A REFUSED STDIN BRIEF DOES NOT LEAK ITS TEMP FILE (review finding, P2 regression) ───────
# ⛔ THE REGRESSION THIS PINS WAS A DELETED LINE, not a wrong rule: `[ -n "$tmpf" ] && rm -f "$tmpf"`
# existed on the refusal path and was dropped while the file was rewritten, so every refusal of a
# stdin brief leaked one temp file — and both shipped stdin callers (`orch-send.sh`, `pr-doctor.py`)
# take that path, on exactly the refusal population #4350 is about. Asserted as a BEHAVIOUR (does a
# refusal leave a file behind) rather than by grepping for the line, so it stays true through any
# rewrite of the cleanup.
L_LEAK="$TMP/L-leak"
mkdir -p "$L_LEAK"
TMPDIR="$L_LEAK" printf 'this brief carries no contract at all\n' | TMPDIR="$L_LEAK" l_gate --check - >/dev/null 2>&1
l_rc=$?; [ "$l_rc" -eq 80 ]; ck $? "(L6a) the unterminated brief is still REFUSED (the arm below would be vacuous otherwise; rc=$l_rc)"
[ -z "$(find "$L_LEAK" -type f -print -quit)" ]; ck $? "(L6b) …and the refusal left NO temp file behind (leaked: $(find "$L_LEAK" -type f -printf '%f ' 2>/dev/null))"

echo
echo "§K the SEVERITY RUBRIC and the ANNOTATION FINDINGS block (#4384) — one boundary, both roles"
# ── WHAT THIS SECTION PINS. `P0/P1/P2` blocking and `P3` non-blocking were declared in both prompts
# and DEFINED in neither, so a reviewer graded an internal comment `P2` to signal diligence and the
# loop re-reviewed prose for six more cycles (measured: `#4363` rounds 5-7, `tortoise#15681` 10 of 13
# commits). The rubric is the definition, and the fixer-side block is what stops a fixer actioning a
# `P3` the reviewer already graded non-blocking. ONE assertion per functionality: the rubric is IN the
# reviewer render (and carries the boundary + the override), it is BEFORE the non-vacuity block (which
# must stay last), and the annotation block is SCOPED to the fixer role.
rub_section() { bash "$GATE" "$@" 2>/dev/null; }
rub_section --section reviewer > "$TMP/renderer-rubric.txt"
rub_section --section fixer > "$TMP/renderer-annotation.txt"
grep -qF 'SEVERITY RUBRIC' "$TMP/renderer-rubric.txt"; ck $? "the reviewer brief carries the SEVERITY RUBRIC (the rank is defined, not guessed)"
grep -qF '### Non-blocking notes (P3)' "$TMP/renderer-rubric.txt"; ck $? "…and the shape a zero-blocking verdict is reported in (### Non-blocking notes (P3))"
grep -qF 'internal code or test COMMENT' "$TMP/renderer-rubric.txt"; ck $? "…naming the non-blocking class by name: an internal code or test COMMENT"
grep -qF 'UNDELIVERED functional deliverable' "$TMP/renderer-rubric.txt"; ck $? "…and the blocking side it must not be confused with: an UNDELIVERED functional deliverable"
grep -qF 'docs/ops/**' "$TMP/renderer-rubric.txt"; ck $? "…plus the executable/protocol document paths that KEEP blocking force"
grep -qF '**OVERRIDES:**' "$TMP/renderer-rubric.txt"; ck $? "…and the recorded override it carries (#1537), so the narrowing is findable at the point of adoption"
# ⛔ ORDER IS A CONTRACT, NOT A PREFERENCE: `## MUTATION ATTRIBUTION` must stay LAST in the reviewer
# render (§F truncates from its heading to build a brief complete in every other respect).
rub_last="$(grep -n '^## ' "$TMP/renderer-rubric.txt" | tail -1 | cut -d: -f2-)"
case "$rub_last" in *'MUTATION ATTRIBUTION'*) rub_order_ok=1 ;; *) rub_order_ok=0 ;; esac
[ "$rub_order_ok" -eq 1 ]; ck $? "the rubric is spliced BEFORE the non-vacuity block (last section: ${rub_last})"
grep -qF 'ANNOTATION FINDINGS' "$TMP/renderer-annotation.txt"; ck $? "the fixer brief carries ANNOTATION FINDINGS (fix blockers; leave a P3 alone)"
grep -qF 'A fixer acts on BLOCKING findings' "$TMP/renderer-annotation.txt"; ck $? "…stating that only blocking findings are actioned"
! grep -qF 'requirements above' "$TMP/renderer-annotation.txt"; ck $? "…with no positional claim about where the requirements sit (false in the generated brief)"
! grep -qF 'in this brief' "$TMP/renderer-annotation.txt"; ck $? "…and no self-reference to text 'in this brief' (absent from the standalone render)"
# SCOPE: the annotation block authorises leaving a finding alone, which is a fixer licence. A lane
# opening new work and a reviewer grading a diff must not be handed it.
for other in lane reviewer worker; do
  rub_section --section "$other" > "$TMP/renderer-$other-scope.txt"
  ! grep -qF '## ANNOTATION FINDINGS' "$TMP/renderer-$other-scope.txt"; ck $? "the ANNOTATION FINDINGS block stays OUT of --section $other (a non-fixer is not licensed to leave a finding alone)"
done
# Each standalone verb answers 0 and renders the same text the section splices — a second copy is how
# two renderings drift, so the verb IS the section's source.
rub_section --review-rubric-section > "$TMP/rubric-only.txt"
grep -qF 'SEVERITY RUBRIC' "$TMP/rubric-only.txt"; ck $? "--review-rubric-section renders the rubric standalone (the verb review-pr.sh splices)"
rub_section --annotation-fix-section > "$TMP/annotation-only.txt"
grep -qF 'ANNOTATION FINDINGS' "$TMP/annotation-only.txt"; ck $? "--annotation-fix-section renders the annotation block standalone"
# The blocks cannot cost the sections their admission (the gate cannot refuse its own advice).
bash "$GATE" --check "$TMP/renderer-annotation.txt" fixer >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "the fixer render with the block still PASSES --check fixer (got $rc)"

echo
echo "================ RESULT: $PASS passed, $FAIL failed ================"
[ "$FAIL" -eq 0 ]
