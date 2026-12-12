---
name: commit-workflow
description: MANDATORY before any git commit, push, or merge. Runs pre-flight (typecheck, tests, pgTAP), creates PR, code-review gate, auto-merge. Skipping bypasses ALL quality gates.
domain: engineering
subjects.team: organisation-design-team
version: 1.1.0
allowed-tools: read write edit bash grep find web_search web_fetch todo_write task
steps:
  - name: preflight_checks
    type: skill
    gate: auto
    produces: [typecheck_ok, tests_ok]
  - name: parallel_check_implement
    type: gate
    gate: checkpoint
    token_phase: implement
    requires: [preflight_checks]
    # #4907: before committing, resolve `$AGENT_INFRA_PATH` — a required
    # prerequisite per AGENTS.md (NO `$HOME/agent-infra` default fiction; if
    # unset, the pending-gate guidance says to set it) — and run the absolute
    # path `…/scripts/parallel_work_check.sh implement` (C4 — pre-merge symbol
    # re-check + base-drift). The pending-gate guidance prints the resolved
    # command — use that form (it is escape-regex-safe); do NOT run
    # `$PARALLEL_CHECK_BIN`/`env PARALLEL_CHECK_BIN=…` at the gate (not in the
    # escape allowlist); `.sh|.py` suffix required. Fail-closed gate; read /
    # loop_enforcer are the in-session escape, and so is the stale-branch
    # remedy the verdict prescribes (git fetch, git rebase origin/main, git
    # rebase --continue, git status, git diff, git add — #1418); operator
    # force-pass via /tmp/parallel-check-force.json.
  - name: stage_and_commit
    type: skill
    gate: auto
    requires: [parallel_check_implement]
    produces: [commit_hash]
  - name: create_pr
    type: skill
    gate: auto
    requires: [stage_and_commit]
    produces: [pr_number]
  - name: code_review_gate
    type: skill
    gate: verifier
    requires: [create_pr]
    produces: [review_approved]
  - name: merge_and_deploy
    type: skill
    gate: verifier
    requires: [code_review_gate]
    produces: [merged]
  - name: cleanup
    type: skill
    gate: auto
    requires: [merge_and_deploy]
    produces: [worktree_removed]
---
> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.

**Which review? Route the artifact class first (agent-infra#2861).** Read the PR's `### Review Scope Contract` `Class:` line and consult `review-discipline`: a `docs-marketing` artifact is reviewed against its marketing canon (category architecture, positioning, SEO target) and **not** for code correctness or absolute factual correctness; `docs-product`, `ops-infra`, `protocol`, `gate-enforcement` and `research-decision` each answer to their own canon. A non-code artifact is **not** routed through the code panel's default question set — that is what made reviews raise side facts. One consequence, stated so the sentence is not read as an exemption: **the panel still runs** — same count, same head-bound attestation, same rail — it is simply *asked its class's questions* from the class row. The class selects **questions**, never reviewers (`review-discipline` §Boundaries), and it never selects **which review produces the attestation**: check (c) accepts only the recorded review's marker at the head, so a verdict from another discipline's pipeline is *reporting evidence* — cite it in a comment — and is **not** the head-bound record. Where a discipline owns a review pipeline (e.g. `docs-marketing` via `seo-content-generation`'s content reviewers against the marketing canon), its verdict is cited **alongside** the recorded review, not instead of it. Acceptance is coverage of the contract's `R<n>` surface, not a cycle count. Missing contract → class `code`, recorded as `class-uncertain`.

**AI review gate (merge):** merge proceeds when the review APPROPRIATE TO THE ISSUE
CONTENT is clean (**zero blocking findings** — the disposition rule is `code-review` §"Finding
disposition": a finding blocks only when it is attributable to this change AND names the wrong outcome
it can produce; a non-blocking finding is filed as an owned follow-up, not resolved here) AND pre-flight tests passed (per `01-preflight.md` risk tier —
regression check for code PRs) AND the verification gate verified the staged files. `code-review`
Step 3.6 resolves the risk class (which caps the reviewer count per `proportional-gates`
§Review Cycles) and the PR diff surface (which selects WHAT is examined, never how many
reviewers run); `test-routing` dispatches the verification domain. The merged reviewers are:
always-on **A** (Guidance & History) and **B** (Correctness & Security — bug scan as two ORDERED
passes, blind diff scan first then deep caller/callee, plus the security-review discipline,
HIGH-confidence findings only, research-before-report); surface-matched **C** (Architecture &
Data) and **D** (Surface & Config — UX consistency/coverage/realism + config validation); and
**E** (Infrastructure — Skill Infrastructure / Ontology & Templates / Extension Safety) only when
`INFRA_RISK` is set. Low risk class → the panel is B alone (one reviewer round, both of B's
bug-scan passes, no re-review loop); reviewer E still fires whenever `INFRA_RISK` is set, at
every class. UX verification
additionally routes through `ux-verification` (test-routing); research/docs → proportional review.
No human approval required for technical merges.
**Human escalation (only):** P0 findings requiring an architectural or security decision
(irreversible ops, data loss, security breach) — and only after the code-review fixer loop
escalation is exhausted (per the `code-review` skill, Step 6.5 Orchestrator Escalation).
**Verifier gate:** dispatches AI reviewers. Pipeline auto-advances when clean.



> ⛔ **When you don't follow this skill fully, push will stall and commit will fail. That's the guard we designed. You must follow the skill.**

# Commit Workflow

> **Ontology:** `tortoise/docs/ONTOLOGY.md` (v3.1, canonical) — fetch: `gh api repos/daniel-ospina/tortoise/contents/docs/ONTOLOGY.md --jq .content | base64 -d` (§5 = controlled vocabulary).

> ⛔ **This file is an index — it describes WHAT the skill does, not HOW to execute it.**
> The actual workflow with mandatory quality gates (pre-flight checks, code review, migration safety, verification) is in the workflow/*.md files below.
> **Why:** This skill gates operations that mutate production state or bypass quality checks. Skipping the workflow files means those gates are silently skipped — commits may bypass tests, PRs may lack review, migrations may deploy unsafely.
> **What to do:** Read every file listed under "What you are missing" below before performing any operation this skill covers.


## Extension-Enforced Gates (per-gate scoping)

Two Pi extensions enforce the quality gates below. Neither is a blanket tier rule — each has its own scoping mechanism, and neither is bypassed for code-bearing sets:

### Review Enforcer (`review-enforcer`)
Blocks `git commit/push` and `gh pr create/merge` unless ≥1 sub-agent was dispatched this session (the `task` tool or the specialized-agent `subagent` tool — any dispatch counts).

- **Scope:** **uniform ≥1-dispatch block — every tier (micro, standard, complex, unknown/unlabeled) blocks at 0 dispatches (#485)** — see the REVIEW-ENFORCER-TIER-RULE fence in `workflow/01-preflight.md` (machine-read; drift-pinned to `TIER_RULE` in `extensions/review-enforcer/index.ts`)
- **What it wants:** ≥1 sub-agent dispatch before any git op
- **What to do:** Dispatch a reviewer sub-agent that returns a verdict on the diff — even a one-line reviewer must state whether the diff is sound ("NO ISSUES FOUND" or a list of issues), however small the diff. The ≥1-dispatch floor is content-free by design (#485 F2) — it counts the dispatch, not the verdict — but the reviewer you dispatch is expected to review, not to rubber-stamp. Code-bearing sets satisfy the floor via VGATE's own [VGATE] verification dispatch, whose PASS is the code-set equivalent of a returned verdict; docs-only sets dispatch a lightweight reviewer naming the diff and returning its verdict.
- **Bypass:** `AGENT_SKIP_REVIEW_GATE=1` (emergency only)

### Verification Gate (`verification-gate`)
Blocks `git commit` unless every file the commit records has been verified by a `[VGATE]` sub-agent — **content-SHAPE gated, not tier-gated**.

- **Content-shape exemption:** docs/CSS/static-only file sets (no build-output path segment) skip VGATE at ANY tier; code-bearing or mixed sets are NEVER exempt — see the VGATE-SHAPE-RULE fence in `workflow/01-preflight.md` (machine-read; drift-pinned to `SHAPE_EXEMPT_EXTENSIONS` + `BUILD_OUTPUT_SEGMENTS` in `extensions/verification-gate/index.ts`)
- **What it wants:** A `task` dispatch with `[VGATE] verify files:<paths>` in the prompt
- **Response format:** Must include `PASS` on its own line, or valid JSON: `{"status": "PASS", "failures": [], "verified_files": [{"path": "...", "hash": "..."}]}`
- **Gotcha:** Prompt must say `verify files:` (plural), not `verify file:` (singular) — the regex won't match singular.
- **Bypass:** `ELDATO_SKIP_VGATE=1` at session start (disables the gate entirely). `AGENT_ALLOW_MAIN_EDITS=1` no longer disables VGATE — it is the worktree-guard bypass only (#7470). Scope subtraction (`ELDATO_VGATE_NO_SUBTRACT=1`, #755) is a separate, always-on-narrowing opt-out documented in `workflow/01-preflight.md` — it makes the gate stricter, not weaker.

### Public-Repo Hygiene (`tools/public_repo_hygiene.py`, when the repo ships one)

If a public repository ships `tools/public_repo_hygiene.py` (or its git hook), **honor its refusal**: move the private strategy/competitor/GTM doc to the private company repo (`${PREMISE_LABS_PATH:-../premise-labs}/`), or take the override it prints — `audience: public` YAML frontmatter, or an inline `# public-repo-ok: <reason>` — only when the doc is intentionally public — and a doc also marked `audience: private` or `confidential: true` is never overridden the other way. Never bypass the hook with `--no-verify`.

## What you are missing

- [ ] `workflow/01-preflight.md` — git lock check, integration tests, typecheck, build, pgTAP, issue/branch/tier detection
- [ ] `workflow/02-commit-pr.md` — staging, commit message, draft PR, tier fallback classification
- [ ] `workflow/03-code-review.md` — code review gate, fix loop, NVIDIA pattern scan, tier scaling
- [ ] `workflow/04-merge-deploy.md` — merge, edge function deploy, migration safety verification
- [ ] `workflow/05-cleanup.md` — branch cleanup, worktree teardown, post-merge documentation & memory verification (read-only)

## What fails if you skip

| If you skip... | This breaks... |
|----------------|----------------|
| All sub-files | Raw git commit runs without lock check, tests, or typecheck. No PR created. No review gate. |
| `workflow/01` | Stale .git/index.lock blocks commit with exit 128. Integration tests skipped — broken code merged. Type errors pass through. pgTAP not run on migrations. Review enforcer and verification gate steps skipped — commit blocked with no clue why. |
| `workflow/02` | No issue link in commit message. Draft PR not created. Tier misclassified — complex migrations get micro treatment (code review skipped). |
| `workflow/03` | Code review entirely skipped. P0 bugs in PR diff undetected. No fix loop runs. Standard+Complex projects ship unreviewed. |
| `workflow/04` | Merge fails because branch not ready. Edge functions not deployed to Supabase. Migration safety checks skipped. |
| `workflow/05` | Stale branches accumulate on remote. Worktrees not cleaned up — disk space leaks. Design docs not synced to repo mirror. A doc/memory update attempted at Step 4 lands in the SHARED HUB (Step 3.8 has already torn the worktree down) — blocked by main-worktree-guard, or destructive/PR-polluting if it is not (#648). |
---
> Continue following the workflow as mandated by this skill. Do not skip steps.
