---
name: issue-creation
description: Use when creating GitHub issues, when epic-decompose generates child issues, or when a standalone feature needs an issue with O/I/T, affiliation, and domain-aware complexity before planning begins.
domain: capability
subjects.team: organisation-design-team
allowed-tools: read write edit bash grep find web_search web_fetch
version: 2.0.0
---

> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.

# Issue Creation

## Overview

Creates GitHub issues with three required sections: **Objective/Indicator/Target (O/I/T)** (what, how measured, bar), **affiliation** (who owns it), and **domain-aware complexity** (how hard, which domains). Non-micro issues also carry a verified **Tortoise Goal/WorkItem/Decision alignment** so tickets are never isolated from the operating model. Everything else is important context.

**Announce at start:** "I'm using the issue-creation skill."

### When to Use

- When `epic-decompose` creates child issues (batch mode)
- When creating a standalone issue (no epic)
- When an issue exists but lacks O/I/T, affiliation, or complexity ratings

### When NOT to Use

- When planning an existing issue for implementation → use `issue-scoping` and the rest of the issue workflow skills.
- When the issue already has all three required sections → skip

---

## Repository Hygiene — Public vs Private (ALL issues, including micro)

Before filing, determine repo visibility with `gh repo view --json isPrivate --jq .isPrivate` (a visibility that cannot be established is treated as **PUBLIC**).

When filing in a **public repo**, NEVER paste private repository URLs, private issue numbers, confidential Tortoise notes, or confidential/private planning titles into the public GitHub issue body or comments. Keep cross-repo linkage inside Tortoise (or on private repo issues); cite only public-safe canonical IDs/summaries on public issues.

---

## Micro Fast-Path

For trivial fixes with zero ambiguity, skip §1.5 (Tortoise alignment/wiring) and sections 2–4 and create directly. Repository hygiene above and the root-cause symptom check below still apply to every issue:

**Conditions (ALL must be true):**
- 1–5 line change, single file
- No significant UX, ontology, architecture, content, config, research, or org-infra impact
- The fix is obvious from a one-line description
- O/I/T is micro and self-evident (e.g., "Fix typo in README")
- The file being changed has at least one existing test. If the file has zero test coverage and the change touches logic (not pure strings/constants), upgrade to `complexity:standard` — the file needs test infrastructure before adding more code.

The fast-path **skips the `## RESEARCH FIRST` block** (below) along with sections 2–4, and only while
it stays micro: "no research impact" is one of the conditions above, so a body that needs the pass was
already not a fast-path body. Promotion is one-way — a micro issue that grows past micro is re-authored
through the §5 template and gains the block then (agent-infra#4382).

```bash
# CALL 1 of 3 — learn the path first, so the `write` tool has something to write to.
# It is unique to this CHECKOUT (#729): a fixed /tmp name lets two concurrent lanes publish
# EACH OTHER's body. (Two sessions in the SAME checkout still share this one — the #729
# residual, not something this path fixes.) Echo it; do not keep it in a variable (see below).
echo "${TMPDIR:-/tmp}/pi-issue-body-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1).md"

# CALL 2 of 3 — write the body to THAT path with the `write` tool.

# CALL 3 of 3 — file it. Repeat the derivation INLINE: every bash tool call is a fresh
# shell, so a `BODY=…` set in an earlier call is empty here and `--body-file "$BODY"`
# would pass an empty path. (Same rule as `commit-workflow/workflow/02-commit-pr.md`.)
gh issue create --title "fix: <one-liner>" --label "complexity:micro" \
  --body-file "${TMPDIR:-/tmp}/pi-issue-body-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1).md"
```

**Why `--body-file` and never an inline `--body "…"`** (#3445): an inline body goes *into
the shell command string*, which the hub-state guard scans for version-control verbs — so an
issue whose body quotes a **destructive** verb (`git pull`, `git rebase`, `git reset`, a branch
`-D`, a force-push) is unfilable that way, and infrastructure and guard-bug reports are made of
exactly those. Passed by file, the body never enters the command string, so nothing scans it (the
property the guard states for its own payloads: *"File / module / stdin payloads are NOT
content-gated here"*). Write the body in its own call and `gh issue create` in another; the same
rule covers any issue/PR body (see `commit-workflow/workflow/02-commit-pr.md`, including the `#729`
path derivation). Run it **inside the repo**: the name is unique per checkout because of
`git rev-parse --absolute-git-dir`, so from outside a git repo that substitution yields one shared
name for every lane on the box (and two sessions in the same checkout share it by construction).

⚠️ **The title and label are ALSO part of the command string.** `--body-file` moves the *body* out of
it; a `--title "… git pull --ff-only …"` is still scanned, and is still refused. And unlike a hub
block, **filing from a worktree does not lift the title refusal** (measured: a plain `echo` merely *mentioning* the
verb is refused from a linked worktree — the refuse happens because no git invocation can be
resolved in a mention, so the arm cannot worktree-exempt it). So a report whose TITLE names a
destructive verb keeps the verb in the body and words the title around it ("false block on a
read-only sync command"). Body and file are solved; the title is not (#3445 Residual 5).

---

## Section 1 — O/I/T (Objective, Indicators, Targets)

Every issue starts with what outcome it achieves, how we know it's done, and what "done" looks like.

### Objective

State in one sentence. Can be either:
- **A problem:** "Users can't reset passwords from the login page"
- **A function:** "Password reset flow for the auth module, needed for self-service account recovery"

**Nudge:** If you can't state the objective in one sentence, the issue isn't ready to be created. Go back and clarify the scope (clarifying questions).

### Indicators

How will we know it's done? At least 2 measurable indicators (single-indicator invites Goodhart's Law gaming):

```
✅ "Login flow passes 3 test scenarios AND TypeScript compiles clean"
✅ "Page loads under 2s (Lighthouse) AND no console errors"
❌ "Code compiles" (single indicator — what about tests? what about behavior?)
```

### Targets

The bar for each indicator:

```
- 0 type errors
- All 3 test scenarios pass
- Lighthouse score ≥ 90
```

### Body lint — four assertions, run before you file (agent-infra#2861, agent-infra#4382)

O/I/T is a **body lint at creation**, not a workflow stage: nothing downstream can decide what the issue meant to achieve, so the check belongs where the fields are authored. Assert, against the body you are about to create:

Assert on the shape **§1 above actually emits** — an `##`/`###` heading (`Objective`, `Indicators`, `Targets`), not a `**Bold:**` field, which §1 does not produce:

1. The `Objective` heading is present and its body is non-empty — one sentence, a problem or a function.
2. `Indicators` has **≥ 2** list items, and each names something observable (a test, a count, a measured value) rather than a mood.
3. `Targets` has **≥ 1** list item, and every indicator has one.
4. The body carries the `## RESEARCH FIRST` mandate from §5 **verbatim** — all four labels
   `INTERNAL:`, `EXTERNAL:`, `RUNG:` (a rung number AND a named tool) and `CONTRADICTION TEST:` — unless
   the body was created on the micro fast-path, which is exempt (§ Micro Fast-Path).

Any failure = do not file; fix the body. 1 and 3 are decidable mechanically; **2's "observable" is a judgement, and is stated as one** — the count is the mechanical half, the quality of the item is the author's. An automated equivalent (`check-pipeline-compliance.sh`, sequence step 2 of #2861) can only check presence and counts, and a *stage* would have to invent the judgement it does not have.

4 is the same contract `scripts/orchestrator-harness/brief-gate.sh` enforces on a dispatched brief
(missing a label, or a `RUNG:` with no rung number or no named tool, is exit 80 there), applied one step
earlier: an issue handed **straight to an agent, outside the orchestrator dispatch harness**, never meets
that gate, so creation is the only place the mandate can be attached (#2258 forbade the mandate living
only in the dispatcher's memory; #4382 is the same fix for the issue-body path). The block is **not** a
fifth invention — it is the canonical text, drift-pinned byte for byte to
`brief-gate.sh --section lane`'s research section by
`scripts/orchestrator-harness/research-first-parity.test.sh`.

---

## Section 1.5 — Tortoise Graph Alignment (Pre-Filing & Bidirectional Wiring)

Applies to **all non-micro issues** (`complexity:standard` and `complexity:complex`). If complexity is not yet assigned (§3), run this check for anything that is not clearly a micro typo fix; you may draft O/I/T first, but **finalize Targets only after this alignment**. Micro typo fixes skip §1.5, but still run the root-cause symptom check when the fix might duplicate an existing root issue.

**Why:** an issue that is not connected to its Goal, WorkItem, Decisions, and Objects becomes an isolated ticket — the next agent cannot see why it exists, which decision constrains it, or what it is part of.

### Step A — Pre-Filing Alignment Check (before finalizing O/I/T and Targets)

Query Tortoise before writing the issue body. Capture the baseline `tortoise_graph_overview(section="structure_check")` output first, so "new" warnings can actually be compared after your writes:

- Use `tortoise_search_knowledge` and `tortoise_graph_overview` to find:
  - the governing **Goal** (`core:goal`),
  - the active **WorkItem** / parent **Program** (`core:WorkItem`),
  - recorded **Decisions** (`eventKind: "decision"`),
  - affected **Objects / Components**.
- **Root-cause symptom check:** if this is a symptom of an existing open root issue, comment there with your evidence instead of filing a peer issue (applies to every issue, including micro).
- **Contradiction test:** run it against recorded Decisions before writing Targets. If the proposed Targets would contradict a recorded Decision, do not file an issue that silently overrides it — reopen/argue the decision in its own home with evidence (see `AGENTS.md` USER QUESTIONS PROTOCOL).
- **Product Over Process admission gate:** for infra/process/machinery work, classify the item **A** or **B** before filing (see `AGENTS.md` Product Over Process). Category A is filed as usual; category B requires a stated consequence of leaving it unfixed — if the honest answer is "nothing but time", do not file it.
- **Wire the WorkItem:** reuse an existing matching `core:WorkItem`; if none exists, create one and connect it:
  - `supports` → governing Goal,
  - `hasPart` ← parent Program/Epic (the Program hasPart the WorkItem) when part of a multi-issue effort,
  - `dependsOn` → upstream WorkItems,
  - link related Objects / Components.
- **Align O/I/T:** the GitHub Objective, Indicators, and Targets must agree with the Tortoise Goal / WorkItem and recorded Decisions. Start the issue body with a `## Goal Cascade (Tortoise)` block citing the exact `WorkItem`, `Parent Goal`, `Feeds`, `Governing Decisions`, and affected `Objects / Components` IDs (see §5 template).

### Step B — Post-Filing Bidirectional Write-Back

Immediately after `gh issue create` returns the issue URL:

1. Write the GitHub issue URL back into the matching Tortoise `core:WorkItem` **description** with `tortoise_update_knowledge(id=<workitem-id>, props={"description": "<existing description>\nGitHub issue: <issue-url>"})` (append, do not erase existing context).
2. Re-run `tortoise_graph_overview(section="structure_check")` and verify there are **zero new structural warnings** compared to the baseline captured in Step A. If pre-existing warnings exist, note them; do not introduce new ones.
3. If write-back fails, state it explicitly in the issue/PR handoff and follow **Fix Broken Infrastructure** — do not silently drop the link.

### Degraded Mode (Tortoise MCP unavailable)

Never silently skip alignment and never fabricate Tortoise IDs. If Tortoise MCP or its CLI is unavailable, state it explicitly in the issue body with the exact marker `**Tortoise Alignment:** degraded — <tool + error>` (and use `degraded — <tool + error>` in the Goal Cascade `WorkItem` field), then follow **Fix Broken Infrastructure** (diagnose and fix the root cause, or get explicit human authorization before changing the workflow).

---

## Section 2 — Affiliation (Team / Role)

Who owns this work.

### Resolution Order

1. Inherit from parent epic (`**Team:** <slug>` in the epic's issue body)
2. Environment: `AGENT_SESSION_TEAM` / `AGENT_SESSION_ROLE`
3. Org data SOR: swarm Supabase SOR (teams/roles tables) via `node scripts/swarm-org.mjs resolve-role <slug>` or `list-teams` (requires `SUPABASE_URL_ORG_DATA` + `SUPABASE_SERVICE_ROLE_KEY_ORG_DATA`; derived YAML mirror: swarm repo `operations/subjects/*.yaml`)
4. Escalation: if unresolved or SOR unreachable → `**Team:** unknown` (triggers escalation comment)

### Apply Labels

```bash
node scripts/swarm-org.mjs list-teams | grep -q "\"slug\": \"$TEAM\"" && \
  gh issue edit $ISSUE_NUMBER --add-label "team:$TEAM" || \
  echo "[issue-creation] team:$TEAM label skipped — verify team exists in swarm SOR" >&2
```

Fail-open — labeling never blocks creation. (The eldato-era `scripts/subjects-labels.cjs` was never vendored into agent-infra and is superseded by the swarm Supabase SOR — see #102.)

---

## Section 3 — Complexity Rating (Domain-Aware)

Rate only the domains this issue touches. Overall tier = highest rated domain.

### Available Domains

| Domain | What It Covers | Verification Triggered |
|--------|---------------|----------------------|
| **UX** | UI/component changes | ux-verification, test-e2e |
| **Architecture** | System design, integrations, multi-file | test-integration, test-e2e, architecture review |
| **Ontology** | Data/schema changes | schema-correctness review |
| **Content** | Editorial, deals, guides | content-verification → reviewers |
| **Config** | Infra, CI, env, scripts | config-validation → check scripts |
| **Research** | Investigation, analysis | research-verification → adversarial review |
| **Org Infra** | Skills, pipeline, process, conventions | skill lint, conventions check |

### Rating Per Domain

| Rating | Criteria |
|--------|----------|
| **low** | Trivial change within approved patterns. No new decisions needed. |
| **standard** | Moderate change. Some new decisions, but bounded scope. |
| **complex** | New patterns, cross-system, security surface, or uncharted territory. |

### Overall Tier

- All domains low → **micro**
- Any domain standard, none complex → **standard**
- Any domain complex → **complex**

Apply label: `gh issue edit $N --add-label "complexity:<micro|standard|complex>"`

---

## Section 4 — Relevant Context

Pull context from the parent epic or project. Be thorough — missing context causes downstream rework.

### If Epic-Linked

1. Read the epic plan doc (`docs/epics/.../plan.md`)
2. Extract relevant decisions: approved architecture, data model, UX decisions, migration phase
3. Link the epic: `**Epic:** docs/epics/.../plan.md`
4. Link relevant research: `**Research:** docs/epics/.../research-brief.md` (or "none")
5. Note what this issue inherits vs what's new
6. Pull the epic's test-design surface map (epics run the Test-Design Gate before Plan — issue number recorded in the plan doc). Name the surfaces this issue touches and derive the `### Verification Checklist` section from them. If no test-design exists (grandfathered epic or standalone), write "none — no epic test-design" and skip the surface map derivation.

### If Standalone

- Link any related issues: `**Depends on:** #N` or `**Related:** #N`
- Note affected components: `**Components:** auth, payment`
- No inherited context — all decisions are new

### Inheritance Double-Check (epic/project-linked only)

Before creating the issue, verify nothing was forgotten from the parent. This catches what agents otherwise type by hand and miss:

- [ ] **O/I/T alignment** — does this issue's objective trace to the parent's goal?
- [ ] **Decisions** — any UX, data model, or architecture decisions from the parent that constrain this issue?
- [ ] **Team** — inherited correctly? (check parent's `**Team:**` field)
- [ ] **Dependencies** — any sibling issues this must wait for? (check parent's decomposition section)
- [ ] **Phase** — which migration phase or priority order does this belong to?
- [ ] **Research** — does the parent have a research brief with findings relevant here?
- [ ] **Test-design** — does this issue's verification checklist derive from the epic's integration-surface map, covering every surface this issue touches?

### Research
Two independent questions — an issue body must answer both without conflating them:

1. **Investigation** — does implementation need external knowledge or codebase research first? If yes, say what (and link any brief via `**Research:**`). For standard+complex issues this feeds `issue-scoping` Phase 1.5's `### Axis Research` matrix (`task-workflow-standard` merges both granularities into its one `<!-- research: v1 -->` block instead — agent-infra#2861) (external best-practice research per axis). For micro issues, skip.
2. **Open decisions** — which design choices must the Scope stage resolve? List them explicitly under `### Research Needed`. This is independent of question 1: "no investigation needed" says nothing about whether decisions are still open.

**Never write "None — scope is clear" in `### Research Needed`:** "no research needed" answers only the investigation question — scope is not "clear" by default, and the Scope stage re-derives the approach regardless. An issue body that asserts a fix ("the fix is X") states the author's **hypothesis**, never a settled plan — `issue-scoping` treats it as a hypothesis to verify in the double diamond.

---

## Section 5 — Create Issue

### The `## RESEARCH FIRST` mandate (agent-infra#4382)

Every issue body carries the canonical `## RESEARCH FIRST` block, which sits in the template below
between the `research-first` markers — so copying the template carries the mandate with it.

It is the SAME text `scripts/orchestrator-harness/brief-gate.sh --section lane` prints (its research
section: everything above its `## PREVIOUS WORK` heading), and
`scripts/orchestrator-harness/research-first-parity.test.sh` compares the two **byte for byte**, so the
two homes cannot drift: change the wording in `brief-gate.sh`, never here and never in a filed issue.

**Why the text and not a pointer at the script** (#4382's open decision 1): a rule an author must
remember to fetch is exactly as strong as the weakest author — the argument `brief-gate.sh` makes for
the dispatch path (#2258: two lanes in one day acted on a false premise, one re-derived a root the
tracker already held, one opened a duplicate PR; both brief defects). A physical copy under a named
marker is also the shape this tree already uses for this class (`reviewer-preflight.test.sh`
§F.3/§G.3, and `templates/LANE-BRIEF.md`), and it is the only version a test can see: "the author ran
the script" leaves no artifact.

**Copy it verbatim.** The four labels are the mandate whoever implements the issue executes; do not
pre-fill `INTERNAL:`/`EXTERNAL:` with your own conclusions, or the copy stops being the canonical block
(the pin reds) and the implementer inherits a stale premise instead of doing the pass. Leaving the
`⛔ REPLACE` note on the `RUNG:` line as written is correct — the rung is the implementer's cost
decision, and a `RUNG:` that names a rung number and a tool is admitted as-is.

The `## PREVIOUS WORK` block is deliberately **absent** here: `CLAIM:`/`WIP:`/`BRANCH:`/`WORKTREE:`/
`PRIOR:` are dispatch-time measurements (`refs/claims/*`, `refs/wip/*`, `git worktree list`, agent-infra#3484),
not facts an issue author can know. An issue body is a mandate; `PREVIOUS WORK` is a handover.

⛔ **No CI lint reads the block off a filed issue** (#4382's open decision 3). Issue bodies predate this
mandate, so a repo-wide lint would redden every historical issue — and it would gate on text rather than
on behaviour, the class #4336 Part B refuses. The lint is at creation (assertion 4 in § Body lint) and
the drift pin is on the template.

### Template

```markdown
## Goal Cascade (Tortoise)
- **WorkItem:** <core:WorkItem ID or "degraded — <tool + error>">
- **Parent Goal:** <core:goal ID and name>
- **Feeds:** <parent Program/Epic or "none">
- **Governing Decisions:** <decision IDs/summaries or "none — no recorded decision reaches this work">
- **Objects / Components:** <IDs/names or "none">

**O/I/T:**
- Objective: <one sentence — problem or function>
- Indicators: <at least 2 measurable indicators>
- Targets: <bar for each indicator>

**Team:** <slug or "unknown">
**Complexity:** <micro|standard|complex>

**Epic:** <path or "standalone">
**Research:** <path or "none">
**Depends on:** <#N or "none">
**Components:** <list or "none">
**Tortoise Alignment:** <WorkItem ID → Parent Goal ID; Governing Decisions — or "degraded — <tool + error>">

### Context
<relevant decisions from parent epic, inherited context, or "Standalone — no inherited context">

### Research Needed
<one of: (a) investigation required — what to research and why; (b) open design decisions the Scope stage must resolve — list EACH explicitly (non-empty = the solution is NOT settled); (c) "None" only when both (a) and (b) are genuinely absent. Never "None — scope is clear": no investigation ≠ no open decisions. A body that prescribes a fix states a hypothesis for Scope to verify — not the plan.>

### Verification Checklist
- [ ] **Tortoise Alignment:** matching `core:WorkItem` exists and is wired to its Parent Goal (and parent Program/`dependsOn` when applicable); GitHub issue URL is written back onto the WorkItem description; `structure_check` reports no new warnings vs baseline — or `**Tortoise Alignment:** degraded — <tool + error>` is recorded in the issue body.

Derived from the epic's test-design surface map — one row per surface this issue touches:
| Surface | Test Layer | Expected Verification |
|---------|-----------|----------------------|
| <integration surface> | <unit|pgTAP|contract|integration|e2e|ux> | <what must pass> |

(Standalone or grandfathered epic: "none — no epic test-design")

### Complexity (domain-aware)
| Domain | Rating | Rationale |
|--------|--------|-----------|
| <domain> | low/standard/complex | <why> |

### Fractal Fields
- **Level:** <epic | project | task>
- **OIT:** <see above — populated at creation>
- **E2E:** TBD — populated by Scope stage
- **Verification:** TBD — populated by Verify stage
- **Wiring:** TBD — populated by Decompose stage

<!-- BEGIN research-first — drift-pinned from scripts/orchestrator-harness/brief-gate.sh --section lane (its research section, above the PREVIOUS WORK heading); edit THERE, not here (research-first-parity.test.sh compares this block byte for byte) -->
## RESEARCH FIRST — before you decide anything (agent-infra#2258)

⛔ This is not a formality and it is not deep research. Do this pass BEFORE you write code, file an
issue, or open a PR, and state its outcome in your final message. It exists because two lanes in one
day acted on a false premise: one re-derived a root the tracker already held, one opened a duplicate
PR. Both were brief defects — the lane was never asked to look first.

INTERNAL: read what this repo and its tracker ALREADY hold, before you decide anything: the issue AND every comment (root-cause corrections live there), `git log --all --grep` for a prior attempt, the open PRs touching the same files, the architecture doc for the seam you are about to change. Quote file:line, issue and PR numbers. If the work is ALREADY DONE, settled by a verified Tortoise decision, or already decomposed into other issues, STOP and report that with evidence instead of re-deriving it.
EXTERNAL: look OUTSIDE this repo for how comparable systems solve this — vendor docs, specs, the
    `research` skill (state the rung in the RUNG line below). Say what you looked up and what you
    took from it. Skipping the rung is not allowed; `web_fetch` on a primary source always exists.
RUNG: 2 — web_search model="sonar"   ⛔ REPLACE with the rung you will actually use, naming the tool:
    1 = perplexity MCP (`mcp__seo-intelligence__perplexity_search`) · 2 = `web_search` with the model
    passed explicitly (`sonar`) · 3 = `web_fetch`. If the rung you wanted does
    not load, name the rung you took AND the error you saw — a silent fallback erases the config gap.
CONTRADICTION TEST: Verify prior decisions inside Tortoise. Issues, plans, PRs, chat, code and
    vendor practice are search leads only. Cite the current decision, selected outcome and linked
    rationale. Check supersession, changed assumptions and opposing evidence before relying on it.
    IDs alone and open or unselected records cannot bind. Distinguish no applicable match from an
    unavailable lookup. Reopen conflicts with evidence. Preserve current instructions and safety gates.
<!-- END research-first -->
```

### Apply Labels

```bash
gh issue edit $ISSUE_NUMBER --add-label "complexity:<tier>"
# Team label — resolve team from swarm SOR (see §Section 2), then:
gh issue edit $ISSUE_NUMBER --add-label "team:$TEAM" || true
```

---

## Key Principles

- **This skill creates, not plans.** O/I/T says what and why. Implementation planning (how) happens in `issue-scoping`.
- **Org Infra is a first-class domain.** Skills, pipeline changes, and process work need the same rigor as code.
- **Micro fast-path is for trivial fixes only.** If you're writing more than 3 sentences to explain it, use the full pipeline.
- **Affiliation is mandatory.** An unowned issue is an undone issue. Escalate to human if unresolved or unclear.
- **Context is thorough.** Read the parent epic doc, associated research, context of what happened when the issue was identified, etc. Pull relevant decisions. Don't make the implementer rediscover what was already decided.
- **No isolated issues.** Non-micro issues are connected to their Tortoise Goal, WorkItem, Decisions, and Objects before filing, and the GitHub issue URL is written back to the WorkItem after filing (§1.5).

## Common Mistakes

| Mistake | Fix |
|---------|-----|
| Creating without O/I/T | Every issue needs an objective. If you can't state it, the issue isn't ready. |
| Rating only 3 axes (old system) | Use the 7-domain system. Org Infra changes are real complexity (Capability domain). |
| Skipping context for epic-linked issues | Read the epic doc. Inherited decisions prevent re-litigation. |
| Using micro fast-path for non-trivial work | Fast-path = obvious fix. If you hesitate, use the full pipeline. |
| Planning implementation during creation | Creation = what & why. Planning = how. Don't mix them. |
| Filing an isolated issue with no Tortoise Goal/WorkItem/Decision link | Run §1.5 before drafting Targets: find Goal/WorkItem/Decisions/Objects, add the `## Goal Cascade (Tortoise)` block, and wire the `core:WorkItem`. |
| Skipping Tortoise alignment on non-micro work | Required for `standard`/`complex`; micro typo fixes skip §1.5 (symptom check and repository hygiene still apply). |
| Filing a peer issue for a symptom of an existing root issue | Run the root-cause symptom check and comment with evidence on the existing root issue instead. |
| Contradicting a recorded Decision in Targets | Reopen/argue the Decision in its own home with evidence; never adopt over it silently. |
| Forgetting bidirectional write-back | Immediately after `gh issue create`, append the issue URL to the WorkItem description via `tortoise_update_knowledge(id=<workitem-id>, props={"description": …})` and verify `structure_check` vs baseline. |
| Silently skipping because Tortoise MCP is down | Never fabricate IDs; record `**Tortoise Alignment:** degraded — <tool + error>` in the issue body and follow Fix Broken Infrastructure. |
| Leaking private repo URLs/issue numbers into a public issue | Keep cross-repo links in Tortoise or on private issues; use public-safe canonical IDs/summaries only. |
| Trimming the `## RESEARCH FIRST` block (or prefilling its labels) "to save space" | It is the contract, not decoration. Copy it verbatim: trimmed copy = body lint 4 fails, and a dispatched brief with the same omission is refused (exit 80). |
---
> Continue following the workflow as mandated by this skill. Do not skip steps.
