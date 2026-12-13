<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4382#issuecomment-7569769009 (`<!-- research: v1 -->`) -->
<!-- plan-review: cycles=4, status=capped, version=2.3.0 -->
<!-- cap exit: 3 rounds spent (standard bound); round-3 P3 claim-accuracy findings applied by narrowing, no 4th round — see §8 -->

# #4382 — wire the canonical RESEARCH FIRST mandate into the issue-creation template

## 1. Confirmed problem

`brief-gate.sh` (#2258) refuses a **dispatched brief** that lacks `INTERNAL:` / `EXTERNAL:` / `RUNG:` /
`CONTRADICTION TEST:` — but the refused brief is the only place the mandate ever lives. An issue created
by `skills/issue-creation` and handed **straight to an agent outside the orchestrator harness** meets no
gate anywhere: the author can omit the mandate and nobody downstream can tell it was never asked. The
issue's own proposal ("wire the canonical block into the issue-creation template") follows from that
mechanism rather than from a guess, and the falsification check is the research block's single
`FALSIFIER:` (a second surface needing *different* wording would make equality the wrong relation).
**Confidence:** 90/100.

## 2. Alternatives considered

| # | Alternative | Why not chosen |
|---|---|---|
| A | **A pointer only** — the template says "render `brief-gate.sh --section lane` and paste it" | "The author ran the script" leaves no artifact, so nothing can be checked; it is exactly the #2258 defect (a rule that lives in the actor's memory is as strong as the weakest actor) moved one hop out. Also gives the drift pin nothing to compare. |
| B | **Copy the whole `--section lane` output**, `## PREVIOUS WORK` included | Those five fields (`CLAIM:`/`WIP:`/`BRANCH:`/`WORKTREE:`/`PRIOR:`) are dispatch-time measurements (#3484: `refs/claims/*`, `refs/wip/*`, `git worktree list`). An issue author cannot fill them, so every body would ship five empty slots and teach that the handover is a formality. |
| C | **Embed the research half under named markers + a byte equality** (chosen) | It carries the mandate by construction (a copied template delivers it), and it is the one shape a test can check. See the CONTRADICTION TEST below for why this is the recorded follow-up route and not an adoption over row 3. |
| D | **A new `--section issue` role in `brief-gate.sh`** | A new CLI surface for one consumer, when the render already exists: the research section is derivable from `--section lane` by a heading boundary. Adding a role would also need a `--check` arm to keep the gate from refusing its own advice. |

### CONTRADICTION TEST — the recorded decision this work answers (fresh-context PLAN-VERIFY, finding 1)

The first draft of this plan said row 3 "prescribed" the marker+equality shape. **That citation was wrong,
and the correction is load-bearing.** The #4336 Part A audit's row 3 (§2 of that comment) says:

> "No. Two copies of one text kept in step by a test is the duplication the test creates. `#4367`'s
> measurement applies directly: scanning/comparing bodies is a **net loss**. **Single-source it** (the gate
> emits; the template includes) and the pair disappears."

So a recorded decision **reaches this work, and its stated verdict is single-sourcing, not a pin**. The
pin is the *other* branch of that same record:

- **PR #4372 §4** (the row's disposition, executed): "The audit's remedy ('single-source it…') needs
  either a **generator for the template block** or a **new drift check** — the first is a product/UX
  decision on an authoring surface (a template a controller *copies by hand* cannot simply hold a
  placeholder), the second is a **new check**, which this PR is forbidden to add [under #4336's
  anti-ratchet]."
- **`180ba425f:scripts/orchestrator-harness/brief-gate.sh:1276-1279`** — the PRE-CHANGE blob, cited by sha
  because this PR rewrites that comment (round-2 finding 3; at HEAD the phrase is gone). It states the
  follow-up's shape: "The remedy for row 3 is a ~5-line COPY OF THAT EXISTING SHAPE (a named marker block
  plus an equality), filed as a follow-up — NOT an invented mechanism". The rewritten comment at HEAD
  says the same thing in its own words and points at the suite that now is that follow-up.

**Why the pin branch and not the generator, on the merits (this is the part the plan owed):**

1. **An issue BODY cannot be generated.** The body leaves the repo — it is read by whoever picks the issue
   up, possibly with no checkout and no scripts. A generator would produce one frozen snapshot per body
   anyway, so single-sourcing cannot remove the copy; it can only remove it from the *template*.
2. **The template cannot hold a live placeholder either.** It is copied by hand by a human or an agent
   (§5's own instruction), so the text has to be physically present — which is exactly the condition
   #4372 §4 says makes the generator branch a product decision rather than a mechanical one.
3. **This is not #4367's "net loss" class.** #4367 measured *prose-restatement censuses* over bodies —
   broad scans that red innocent prose and cost 12 runs / 34 broken edits to prepare for. This pin is one
   `cmp` over a 20-line block whose red message names the file and the fix, and whose only legitimate
   trigger is a rewording of the mandate itself. The failure it prevents is the one row 3 named: a
   mandate silently diverging on the path where nothing else checks it.
4. **It does not add a check ALONGSIDE a deletion** (the anti-ratchet's actual prohibition): this PR
   deletes nothing, and the third copy it introduces (the issue template) did not exist before — it is
   guarded on arrival rather than left unguarded like the two existing ones.

Stated plainly as the residual: **the text now has three copies of this wording and one equality**; if
the owner prefers the generator branch, the equality becomes unnecessary and should be deleted with the
copies it guards, not layered on top of them.

**And the population is larger than "three" — measured in round 2 (finding 1).**
`git grep 'RESEARCH FIRST — before you decide anything'` finds FIVE carriers: the render, the two this
suite pins, and `scripts/orchestrator-harness/ai-drainer.sh` (`_gate_block`) and
`scripts/orchestrator-harness/stall-fix.sh:287`, which carry a SHORTER, differently-worded block in their
own generated-brief heredocs. They are **declared and deliberately not pinned**: they are dispatch-brief
generators, and what is measured about them is only that both blocks pass `brief-gate.sh --check` (rc 0
each) when it is run — **not** that they are validated on every dispatch. `ai-drainer.sh`'s `_gate_block`
emits its heredoc only when NO gate script resolves on the box, so on that path nothing validates it
(declared here, not fixed here — the suite header states the same, one object over). Forcing them to this
wording would be a shape pin on a legitimate variant. This is also the
research block's own `FALSIFIER:` firing — a second consumer with a different wording — and the answer is
the narrow claim, not a wider equality.

## 3. Complexity + domains

| Domain | Rating | Rationale |
|---|---|---|
| Org Infra | standard | Skill prose (agent-facing contract) + one new bash suite; no runtime code, no product surface. |

## 4. Integration Surface Map

| Surface | Test layer | Expected verification |
|---|---|---|
| `skills/issue-creation/SKILL.md` (agent-facing prose) | static lint | `node scripts/check-skill-lint.mjs --repo .` — parses, budgets, frontmatter |
| The block's identity with `brief-gate.sh`'s render | bash shard (unit-level equality) | new `research-first-parity.test.sh` §1/§2 |
| The block's position (inside the template a human copies) | bash shard | §4 (fence containment) |
| CI discovery of the new suite | CI lane | `scripts/run-bash-shards.sh --list` contains it (no registration file to edit) |
| A filed issue body (end product) | **none — stated** | No automated layer: bodies are authored by humans/agents through GitHub; §4's creation-time lint (assertion 4) is the only check, and it is a judgement step, not a machine gate |

## 5. Research

See the `<!-- research: v1 -->` comment linked above. The decisions it supports: open decision 1 (embed,
not point) ← findings 1–8; open decision 3 (no lint over filed issues) ← finding 8 + #4336 Part B;
the byte-equality shape ← findings 5–7 and the external render-then-compare convergence.

## 6. Wiring

| Touch point | Type | Covered by | Status |
|---|---|---|---|
| `skills/issue-creation/SKILL.md` §5 template | authoring surface (the mandate's new copy) | `research-first-parity.test.sh` §1, §4 | ✅ |
| `skills/issue-creation/SKILL.md` §1 body lint | creation-time check | prose (assertion 4) + §1 parity (the rules it names are the gate's) | ✅ |
| `skills/issue-creation/SKILL.md` micro fast-path | exemption | prose only — stated as a judgement, no machine check | ⚠️ accepted (named) |
| `scripts/orchestrator-harness/brief-gate.sh` | the ONE home of the text | **comment updated**: its `brief_gate_section` note said "nothing reddens if they drift", which this diff falsifies (fresh-context PLAN-VERIFY, finding 2). It now names the suite that guards both copies, and keeps the anti-ratchet line so a reader does not add a second pin. No behaviour change — and the evidence is the diff itself: it contains **zero non-`#` changed lines** in
`brief-gate.sh` (round-3 finding 1: §1 of the suite compares the skill's block to a render, i.e. two
artifacts of the SAME render, so it cannot prove neutrality against the base — an earlier draft of this
line claimed that and was wrong). | ✅ |
| `templates/LANE-BRIEF.md` | second copy (pre-existing, unguarded) | `research-first-parity.test.sh` §1b — #4336 row 3's stated remedy | ✅ |
| `scripts/run-bash-shards.sh` | discovery of suites | `scripts/*/*.test.sh` glob — no registration needed (verified: suite appears in `--list`) | ✅ |
| `check-pipeline-compliance.sh` check (b)/(d) | merge gate evidence | research comment + this plan comment (`### Wiring`) | ✅ |

## 7. Implementation steps

1. Add the marked block (research half of `--section lane`) to the §5 template; add the mandate
   subsection, body-lint assertion 4, the micro exemption, and a Common Mistakes row.
   **Test:** `research-first-parity.test.sh` §1 equality.
2. Add the parity suite: §1 skill↔render and LANE-BRIEF↔render equalities, §2 validator verdict on the
   shipped block, §3 non-vacuity mutations, §4 fence containment.
   **Test:** the suite itself, run red-on-mutation in a copy tree (moved block / one reworded word /
   LANE-BRIEF reworded → each reds; control green).
3. Save this plan doc + post the plan comment (CI checks b and d), then correct the research record
   where PLAN-VERIFY falsified it.
   **Test:** `bash scripts/check-pipeline-compliance.sh <PR>` reaches (c) only, which the harness
   reviewer mints at the final head.
4. Spell the validator's path LITERALLY at each call site (+ `cd "$ROOT"`) so the suite is runnable by an
   unhatched reviewer, not just by CI and a hatched session (PLAN-VERIFY finding 3, measured: as
   committed → `Form: script-indirection` REFUSED; literal call sites → 22/22 green).
   **Test:** the suite run from an unhatched `task` child.

## 8. Rounds

**Rounds:** 3 (verifiers: 1, class: protocol)

⛔ **Cap exit, disclosed — not a fourth round.** `standard`'s cycle bound is 3
(`skills/proportional-gates` §Review Cycles: Low-Medium). Round 3's three findings were **all P3 and all
claim-accuracy in this lane's own explanatory prose** — the same seam rounds 2 and 3 both found (round 2
found the prose round 1 wrote; round 3 found the prose round 2 wrote). That is the review-churn signal, so
the response was the prescribed one: stop patching the wording and NARROW OR DELETE the claims. All three
are applied above and below; none is outstanding. What is NOT spent is a fourth verifying round — the
bound is spent, and this line says so rather than implying a clean re-check.

One verifier round, 5 findings, all verified against their primary source before anything was applied:

| # | finding (verified?) | disposition |
|---|---|---|
| 1 | P1 — the plan mis-cited #4336 row 3, whose verdict is *single-sourcing*, not a pin (quoted in the CONTRADICTION TEST above) | **APPLIED** — citation corrected, the decision answered on the merits, residual stated |
| 2 | P2 — `brief-gate.sh`'s own comment still says the copies are unguarded, which this diff falsifies | **APPLIED** — comment corrected; re-verified that `--section lane` renders byte-identically (suite §1) |
| 3 | P1 — the suite was REFUSED by `main-worktree-guard` in an unhatched session, so a reviewer could not reproduce a red from it | **APPLIED** — literal call sites + `cd "$ROOT"` (measured: refused as committed, green after); root recorded on #3243 |
| 4 | P2 — research bullet 2 inverted the polarity of its cited page (there, byte-identity is a SKIP, not the acceptance predicate) | **APPLIED** — correction comment on #4382; the convergence claim restated at n=2, which the verified pages support |
| 5 | OUT-OF-SCOPE — research locator 8 resolved at HEAD but not at the base the pass was run on | **APPLIED** — recorded in the same correction comment (the claim it supports is unaffected) |

**Round 2** (fresh context, head `a73df2000`) verified all five round-1 dispositions FIXED against the
artifacts (it ran the suite from an explicitly unhatched env: 22/0), and returned 4 new findings — all
P2/P3, all applied, each re-verified against its source first:

| # | finding (verified?) | disposition |
|---|---|---|
| 6 | P2 — the suite's opening claim ("every artifact that carries a copy") is false: five carriers exist, two (`ai-drainer.sh:1889`, `stall-fix.sh:287`) differ and are not compared | **APPLIED** — claim narrowed to "this wording", the two declared in-band as deliberately unpinned generators, and recorded above as the `FALSIFIER:` firing |
| 7 | P2 — the new `brief-gate.sh` sentence said "each copy sits under a named marker"; `templates/LANE-BRIEF.md`'s research block has none | **APPLIED** — the sentence now says which copy has the marker and why the template's is pinned by heading boundary |
| 8 | P2 — this doc cited `brief-gate.sh:1276-1279` for a quote the PR itself deletes (the mirror of round-1 finding 5) | **APPLIED** — cited as `180ba425f:…` (the pre-change blob), with the reason in-line |
| 9 | P3 — §1b's comment described a whole-render comparison the code does not do, plus a dead `render-whole.txt` write and a no-op `block` call | **APPLIED** — comment matches the code, dead code removed |

**Round 3** (fresh context, head `8bec0b59d`) verified all four round-2 dispositions FIXED against the
artifacts (and re-ran the suite unhatched: 22/0, nothing regressed), then returned 3 P3 findings, all
claim-accuracy in prose and all applied by narrowing:

| # | finding (verified?) | disposition |
|---|---|---|
| 10 | P3 — §6 said "§1 of the suite proves" the render is byte-identical to base; §1 compares two artifacts of the SAME render, so it cannot prove that (mirrored in the issue's round-1 table) | **APPLIED** — claim replaced by the checkable fact (zero non-`#` changed lines in the diff), with the error named |
| 11 | P3 — the Rounds field said 1 while the doc itself recorded a round 2; the skill defines it as rounds SPENT | **APPLIED** — 3, with the cap exit disclosed above |
| 12 | P3 — the suite said the two generator copies are "validated on every dispatch"; `ai-drainer.sh:1887` emits its heredoc only when no gate script resolves, so that copy is validated on NO dispatch | **APPLIED** — sentence narrowed to the measurement (both pass `--check`, rc 0), with the unvalidated path declared as a residual |

Confidence after round 3: the declared surface (R1–R4) is covered by named, mutation-proved checks; every
claim in the lane's artifacts is now either measured or explicitly marked unmeasured.

**Round 4** (fresh context, head `6c1de29d92ba`) re-proved the mechanical core and returned 7 P3
claim-accuracy findings; all applied by narrowing. It is recorded here with `status=capped` rather than
`clean` because no fifth round re-verified these fixes — per `skills/plan-review`'s own vocabulary
(`clean|threat-surface-covered|capped|stalled`) a capped exit is never described as clean.

| # | finding (verified?) | disposition |
|---|---|---|
| 13 | P3 — `skills/issue-creation/SKILL.md` said the copy-into-body case was machine-caught ("the pin reds"), contradicted 8 lines later by "No CI lint reads the block off a filed issue"; the pin reads two files and no issue body | **APPLIED** — parenthetical replaced with what is true (the drift pin guards the TEMPLATE's copy, not a filed body) |
| 14 | P3 — "three required sections" at `:17`/`:30` was stale once this PR made the research block a fourth requirement (an author could pass the stated skip test with no block) | **APPLIED** — both sites now say four required elements and name the block |
| 15 | P3 — the `RUNG:` rule at `:130`/`:135-136` omitted the gate's CLOSED tool vocabulary, so the skill's "same contract" claim was false at exactly the point it is made. Measured: `RUNG: 3 — exa` is refused **exit 80** by `brief-gate.sh` (`BRIEF_GATE_TOOLS` at `:213`) while satisfying the rule as stated | **APPLIED** — both sites now name the closed list (`perplexity`, `web_search`, `web_fetch`, `context7`) |
| 16 | P3 — the suite's marker arm (`grep -qF 'BEGIN research-first'`) was satisfied by `BEGIN research-first-copy`, i.e. by exactly the stale marker its message claimed to exclude (measured: renaming both markers left it green) | **APPLIED as a stronger assertion, not a reword** — now `grep -qF 'BEGIN research-first —'`; re-measured: `BEGIN research-first-copy — …` no longer matches, and the suite stays 22/0 |
| 17 | P3 — `ai-drainer.sh:1889`/`:1887` in the suite header and `:73` of this doc pointed at unrelated `#3882` lane-counting prose; the carrier is `_gate_block()` (the block is at `:2075`, its "no gate script" note at `:2072`, on this head and on `origin/main`) | **APPLIED — as a SYMBOL, not a corrected line number.** A concurrent lane on this same PR reached the same finding and replaced the locator with `ai-drainer.sh` (`_gate_block`); that is strictly more durable (a line number rots on the next edit, a function name does not), so its form was ADOPTED here over this lane's numeric `2075`/`2072` correction at the merge, after verifying `_gate_block` is defined at `:2064` and called at `:2124`. The round-2/round-3 rows above are left AS WRITTEN: they record what those rounds cited, and rewriting a historical finding is not the same act as correcting a live claim |
| 18 | P3 — this doc's marker said `status=clean` directly above a disclosed cap exit | **APPLIED** — `cycles=4, status=capped`. Verified nothing parses the field for a gate decision (`grep -rn 'status=clean' scripts/ tools/` finds only `record-review.sh`'s unrelated `cycles=` parsing), so this is honesty, not a gate fix |
| 19 | P3 — `:371-372`'s comment said "every arm either wins its own `mv` or fails ENOENT", contradicted by the code below it | *(not this PR's surface — raised against the sibling `cadence-nudge.sh` work, out of scope here)* |

### Review Scope Contract
**Class:** protocol

**Risk surface** — what this change can break, each with the check that would catch it:
- R1 **The copy drifts from the gate's text** (someone rewords one side) → `research-first-parity.test.sh`
  §1 equality red; mutation-proved in §3.
- R2 **The block lands where it is not copied** (outside the fence, so the template delivers nothing
  while §1 stays green) → §4 fence containment, mutation-proved (moved out of the fence → red).
- R3 **The mandate indoctrinates a broken shape** (the block the skill teaches is refused by the
  validator, so every issue written from it is unrecoverable at dispatch) → §2 `--missing` + `--check`
  round trip against the SHIPPED validator.
- R4 **The suite never runs in CI** (a test that exists and is never executed) → verified present in
  `run-bash-shards.sh --list`; discovery is the same glob every other suite uses.

**Out of scope — must NOT be raised:** pre-existing gaps in the micro exemption's witness; the wording
of the canonical block itself (owned by `brief-gate.sh`, not this diff); `LANE-BRIEF.md`'s markers
(absent by construction — the suite extracts it by heading boundary and says so); other skills that may
want the block later.

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.
