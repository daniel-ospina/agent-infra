#!/usr/bin/env bash
# research-first-parity.test.sh — the RESEARCH FIRST mandate has ONE home, and the copies that carry
# THIS wording of it are compared to that home BY BYTES, so they cannot drift silently (agent-infra#4382).
#
# ⛔ "THIS WORDING", NOT "EVERY COPY IN THE TREE" — a fresh-context round measured the difference and the
# narrower claim is the true one. `git grep -n 'RESEARCH FIRST — before you decide anything'` finds FIVE
# carriers: the render (`brief-gate.sh`), the two this suite pins (`templates/LANE-BRIEF.md`,
# `skills/issue-creation/SKILL.md`), and two more — `scripts/orchestrator-harness/ai-drainer.sh`
# (`_gate_block`) and `scripts/orchestrator-harness/stall-fix.sh:287` — which carry a SHORTER,
# differently-worded block in their own generated-brief heredocs. Those two are NOT copies of this text and
# are NOT pinned here, on purpose: forcing a generator's variant wording into this equality would be a
# shape pin on a legitimate variant. What IS measured: both blocks pass `brief-gate.sh --check` (rc 0
# each). What is NOT: that they are validated on every dispatch — `ai-drainer.sh`'s `_gate_block` emits its
# heredoc only when NO gate script resolves on the box, so on that path nothing validates it (declared
# here, not fixed here).
# Stated rather than silently excluded — the next author should know the population.
#
# WHY THIS SUITE EXISTS. #2258 gated the research contract on DISPATCHED briefs: a brief without
# `INTERNAL:`/`EXTERNAL:`/`RUNG:`/`CONTRADICTION TEST:` never reaches an agent (brief-gate.sh, exit 80).
# But an issue created by `skills/issue-creation` and handed STRAIGHT to an agent outside the harness
# meets that gate nowhere, so the #2258 failure class — a lane re-deriving a root the tracker already
# held, a duplicate PR — stayed open on that path. The fix puts the canonical block in the issue
# template.
#
# ⛔ WHICH CREATES THE SECOND COPY OF THE TEXT, AND THAT IS THE DEFECT THIS FILE PINS. A copy of a
# mandate is only as good as its equality with the source: a rewording on either side leaves a body that
# LOOKS like it carries the contract and does not. #4336 Part A named exactly this row for
# `templates/LANE-BRIEF.md` ("the duplication is unguarded, so a rewording of either side reddens
# nothing") and stated the remedy: a ~5-line copy of a shape the tree already uses. This suite IS that
# shape — `reviewer-preflight.test.sh` §F.3/§G.3: a named `<!-- BEGIN … -->` block, then an equality
# against the helper's own render, plus the "edit THERE, not here" marker.
#
# §1 is an EQUALITY, not a grep: a grep for `INTERNAL:` is green on a block whose every other line has
# been rewritten. §2 asks the REAL validator (not a re-implementation) whether the block the skill ships
# is the block it accepts. §3 proves §1 and §2 can FAIL — an equality that cannot red is a comment with
# a `ck` in front of it.
#
# Run: bash scripts/orchestrator-harness/research-first-parity.test.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# ⛔ THE VALIDATOR'S PATH IS SPELLED LITERALLY AT EVERY CALL SITE, AND THAT IS DELIBERATE. Do not tidy it
# back into the repo's usual one-variable idiom (an assignment deriving the path, then the variable passed
# as the interpreter's script argument). The pi `main-worktree-guard` reads a script's body to prove its
# nested interpreter calls cannot discard a working tree, and it FAILS CLOSED on a nested script path it
# cannot resolve statically: with the variable form, a suite written this way is REFUSED in an unhatched
# session (`Form: script-indirection`, "the variable is invoked as a script"), while the literal form runs.
# Measured on this box, 2026-12-09 — as first committed: REFUSED; assignment changed to a literal relative
# path with the call sites untouched: still REFUSED; call sites spelled literally plus the `cd` below:
# "21 passed, 0 failed". The guard's own refusal text asks for exactly this ("spell the nested path
# literally IN <script>"), so it is compliance with the guard, not a bypass of it.
#
# The refusal is a residual of the GUARD (#3243 is the open root for its body-scan over-blocks), not of
# this suite: CI runs it as plain bash and never sees the guard, and a hatched session runs it either way.
cd "$ROOT" || { echo "research-first-parity: cannot cd to the repo root ($ROOT)" >&2; exit 2; }
SKILL="$ROOT/skills/issue-creation/SKILL.md"
TEMPLATE="$ROOT/templates/LANE-BRIEF.md"
PASS=0; FAIL=0
ck() { # ck <rc> <message>
  if [ "$1" -eq 0 ]; then printf '  ✅ %s\n' "$2"; PASS=$((PASS+1));
  else printf '  ❌ %s\n' "$2"; FAIL=$((FAIL+1)); fi
}
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

[ -s scripts/orchestrator-harness/brief-gate.sh ] && bash -n scripts/orchestrator-harness/brief-gate.sh; ck $? "the validator exists and parses (it is the ONE source of the text)"
[ -s "$SKILL" ]; ck $? "skills/issue-creation/SKILL.md exists"
[ -s "$TEMPLATE" ]; ck $? "templates/LANE-BRIEF.md exists"

# ── the two extraction shapes ───────────────────────────────────────────────────────────────────
# `block <file> <marker>` — the body between named markers, exclusive. Markers are what make the pin
# unambiguous: without them "which lines are the copy" is a judgement, and a judgement cannot be an
# equality (a block that silently grew a fence, a heading or a trailing paragraph would still "contain"
# the text).
block() { awk -v b="<!-- BEGIN $2" -v e="<!-- END $2 -->" '
  index($0, b) == 1 { f=1; next }
  $0 == e          { exit }
  f' "$1"; }
# `research_section <cycle-file>` — what `--section lane` prints for the research contract: everything
# from the `## RESEARCH FIRST` heading up to (not including) the next `## ` heading, which is
# `## PREVIOUS WORK`. Derived from the render, never restated: a second copy of the BOUNDARY would be
# the same class of defect as a second copy of the text.
research_section() { awk '/^## RESEARCH FIRST/{f=1;print;next} f && /^## /{exit} f' "$1"; }
# `previous_work_section <file>` — the same heading-bounded rule for the handover block. It exists
# because `templates/LANE-BRIEF.md` keeps going after it (the review contract follows), so
# "everything from the heading" would swallow half the template and compare two different documents.
previous_work_section() { awk '/^## PREVIOUS WORK/{f=1;print;next} f && /^## /{exit} f' "$1"; }
# Trailing blank lines are normalised AWAY on both sides, and only trailing ones — stated, so the
# equality is not silently weaker than it reads. (The rendered section ends with a blank separator line
# before `## PREVIOUS WORK`; a marked block in a fenced template ends at its own last text line.)
trim_trailing_blanks() { awk 'NF{n=NR} {l[NR]=$0} END{for(i=1;i<=n;i++) print l[i]}'; }

bash scripts/orchestrator-harness/brief-gate.sh --section lane > "$TMP/render.txt" 2>"$TMP/render.err"
[ -s "$TMP/render.txt" ]; ck $? "the validator renders the canonical lane block (--section lane)"

echo
echo "§1 THE PIN — every copy equals the validator's own render, byte for byte"
research_section "$TMP/render.txt" | trim_trailing_blanks > "$TMP/render-research.txt"
block "$SKILL" research-first | trim_trailing_blanks > "$TMP/skill-block.txt"
[ -s "$TMP/render-research.txt" ]; ck $? "the render's research section is non-empty (an empty side would make the equality vacuous)"
# ⛔ A LENGTH FLOOR, NOT AN EXACT COUNT: the contract is four labels plus their prose, so a block
# trimmed to the heading and one label still "equals" a render trimmed the same way. The floor is the
# non-vacuity half of §1 and the number is stated so a reader can see what it defends.
lines="$(wc -l < "$TMP/render-research.txt" | tr -d ' ')"
[ "$lines" -ge 15 ]; ck $? "…and carries the whole contract, not a stub (${lines} lines, floor 15)"
if cmp -s "$TMP/skill-block.txt" "$TMP/render-research.txt"; then rc=0; else rc=1; fi
ck $rc "skills/issue-creation/SKILL.md's research-first block EQUALS brief-gate.sh --section lane's research section (one home: edit the validator, not the skill)"
grep -qF 'BEGIN research-first —' "$SKILL"; ck $? "…it sits under the named BEGIN marker (the `— ` form: a `research-first-copy` marker does not match, and a stale block is caught by the equality above rather than by this arm)"
grep -qF 'edit THERE, not here' "$SKILL"; ck $? "…and the marker says where the text actually lives"

# §1b — the SAME equality for the other copy, which #4336 Part A row 3 recorded as unguarded (the
# audit's remedy was "a ~5-line copy of the existing shape", and no such arm existed). Same suite, same
# shape: a rewording of `templates/LANE-BRIEF.md` reddens here instead of reaching a controller's brief.
# ⛔ THE TEMPLATE'S RESEARCH BLOCK CARRIES NO MARKERS — it runs from `## RESEARCH FIRST` straight into
# `## PREVIOUS WORK` with no `<!-- END … -->` between them (the only markers in that file are
# `delivery-contract` and `landing-artifacts`), so the marker form above is not available for it and the
# `block` helper returns nothing. Its section is therefore extracted by the SAME heading-bounded rule used
# on the render, and compared against the render's research half — one comparison per half, so a mismatch
# names which half drifted. (The previous-work half is compared separately, right below.)
research_section "$TEMPLATE" | trim_trailing_blanks > "$TMP/tpl-research.txt"
[ -s "$TMP/tpl-research.txt" ]; ck $? "templates/LANE-BRIEF.md's research section is non-empty"
if cmp -s "$TMP/tpl-research.txt" "$TMP/render-research.txt"; then rc=0; else rc=1; fi
ck $rc "…its research section EQUALS the render's (#4336 Part A row 3's remedy: the duplication is now guarded)"
# The template also carries `## PREVIOUS WORK`, which the issue template deliberately does NOT
# (dispatch-time state, agent-infra#3484). Asserting their DIFFERENCE in one direction is what stops a
# later "helpful" edit from copying dispatch-time fields into every issue body.
previous_work_section "$TEMPLATE" | trim_trailing_blanks > "$TMP/tpl-pw.txt"
# The render's previous-work half is its own extraction (not the whole render, which also carries the
# research half the template already matched above).
awk '/^## PREVIOUS WORK/{f=1;print;next} f' "$TMP/render.txt" | trim_trailing_blanks > "$TMP/render-pw.txt"
if cmp -s "$TMP/tpl-pw.txt" "$TMP/render-pw.txt"; then rc=0; else rc=1; fi
ck $rc "…and the template's PREVIOUS WORK section equals the render's (the block a controller copies is the whole contract)"
# The ISSUE template deliberately stops at the research half: claim/WIP/branch/worktree/prior are
# measured at dispatch (#3484), so an issue body cannot fill them — a copy would ship five empty slots
# and teach the next author that the handover is a formality. Asserted on the EXTRACTED block, not on
# the file: the surrounding prose is allowed to name the block it omits.
if grep -q '^## PREVIOUS WORK' "$TMP/skill-block.txt"; then rc=1; else rc=0; fi
ck $rc "the ISSUE template does NOT carry the PREVIOUS WORK block (dispatch-time measurements, #3484)"

echo
echo "§2 THE GATE'S VERDICT — the block the skill ships is the block the validator ADMITS"
# The block is checked by the SHIPPED validator, not a re-implementation: a copy of the rule would be
# free to agree with itself while the gate disagreed (the defect class `reviewer-preflight.test.sh`
# §F.4 names). An issue body carries the research half only, so the ONLY things the validator may
# report missing are the two previous-work requirements — anything else means the block the skill
# teaches is not the block the gate accepts, and every issue written from it would be refused at
# dispatch.
bash scripts/orchestrator-harness/brief-gate.sh --missing "$TMP/skill-block.txt" 2>/dev/null | sort > "$TMP/missing.txt"
printf 'PREVIOUS-WORK-SECTION\nPREVIOUS-WORK-WIP\n' > "$TMP/missing-expected.txt"
if cmp -s "$TMP/missing.txt" "$TMP/missing-expected.txt"; then rc=0; else rc=1; fi
ck $rc "the validator reports ONLY the two previous-work gaps against the skill's block (got: $(tr '\n' ' ' < "$TMP/missing.txt"))"
# …and composed with a previous-work block it is a COMPLETE brief, exit 0. That is the round trip: the
# text an issue carries, plus the handover every dispatch measures, is admitted end to end.
sed -n '/^## PREVIOUS WORK/,$p' "$TMP/render.txt" > "$TMP/pw.txt"
cat "$TMP/skill-block.txt" "$TMP/pw.txt" > "$TMP/composed.txt"
bash scripts/orchestrator-harness/brief-gate.sh --check "$TMP/composed.txt" lane >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ]; ck $? "the skill's block + a previous-work block is a COMPLETE brief the gate ADMITS (exit $rc)"

echo
echo "§3 NON-VACUITY — §1's equality and §2's verdict can FAIL"
# Two mutations of the SKILL's copy, each one a drift a hurried edit really produces: a deleted line
# (someone trims the block "to save space") and a reworded one (someone clarifies the prose in place).
# Each must red §1's comparison AND be named by §2's validator — otherwise the arms above are green on a
# tree where they cannot see drift at all.
awk '!/^RUNG:/' "$TMP/skill-block.txt" > "$TMP/mut-dropped.txt"
if cmp -s "$TMP/mut-dropped.txt" "$TMP/render-research.txt"; then rc=1; else rc=0; fi
ck $rc "MUTANT: deleting the RUNG line MAKES the §1 equality FAIL"
awk 'sub(/before you decide anything/,"when convenient")' "$TMP/skill-block.txt" > "$TMP/mut-reworded.txt"
if cmp -s "$TMP/mut-reworded.txt" "$TMP/render-research.txt"; then rc=1; else rc=0; fi
ck $rc "MUTANT: rewording ONE line MAKES the §1 equality FAIL (a grep-for-labels arm would stay green here)"
bash scripts/orchestrator-harness/brief-gate.sh --missing "$TMP/mut-dropped.txt" 2>/dev/null | grep -qx 'RUNG'; ck $? "…and the validator NAMES the dropped line (RUNG), so the two arms agree about the same defect"
# …and the SAME mutation on the OTHER copy (fresh-context PLAN-VERIFY, #4382: §1b's equality was proved
# only by hand, so `R1: mutation-proved in §3` covered half its surface). A one-word reword of
# `templates/LANE-BRIEF.md` must red its equality too, or the controller-brief copy could drift while the
# suite reads green — the exact state #4336 row 3 recorded.
awk 'sub(/two lanes in one/,"two lanes in a single")' "$TMP/tpl-research.txt" > "$TMP/mut-tpl.txt"
if cmp -s "$TMP/mut-tpl.txt" "$TMP/render-research.txt"; then rc=1; else rc=0; fi
ck $rc "MUTANT: rewording ONE line of templates/LANE-BRIEF.md MAKES §1b's equality FAIL"

echo
echo "§4 THE BLOCK IS IN THE TEMPLATE — a copy of the template carries the mandate"
# This is functional, not positional: the whole claim of #4382 is that an author who copies §5's
# template gets the mandate. A block that sits OUTSIDE the fence satisfies §1 and delivers nothing, so
# the containment is asserted rather than assumed.
awk '/^### Template$/{t=NR} t && /^```markdown$/ && !o {o=NR; t=0} o && NR>o && /^```$/ {c=NR; exit} END{print o" "c}' \
  "$SKILL" > "$TMP/fence.txt"
read -r FO FC <<< "$(cat "$TMP/fence.txt")"
[ -n "${FO:-}" ] && [ -n "${FC:-}" ]; ck $? "the §5 template fence is findable (open ${FO:-none}, close ${FC:-none})"
BEGIN_LINE="$(grep -n '^<!-- BEGIN research-first' "$SKILL" | cut -d: -f1)"
[ -n "$BEGIN_LINE" ]; ck $? "the research-first block is present"
[ "${BEGIN_LINE:-0}" -gt "${FO:-0}" ] && [ "${BEGIN_LINE:-0}" -lt "${FC:-0}" ]; ck $? "…INSIDE the §5 template fence (line ${BEGIN_LINE:-?} between ${FO:-?} and ${FC:-?}), so copying the template carries it"

echo
echo "================ RESULT: $PASS passed, $FAIL failed ================"
[ "$FAIL" -eq 0 ]
