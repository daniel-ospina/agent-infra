---
name: define-product-strategy
description: "Product Strategist role (S1). 7-step process for what to build and in what order. Gap analysis, initiatives, role mapping, workflows plan, coherence review, roadmap."
domain: capability
type: Workflow
subjects.team: organisation-design-team
allowed-tools: read write edit bash grep find web_search web_fetch todo_write task
---

# Define Product Strategy

> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.

Produces the Product Strategy artifact and Roadmap. Takes the S4 product vision as input. Operates within constraints set by the Team Strategy (produced by `define-team-strategy`). Executed by the Product Strategist role.

## Public-Repo Output Guard

Company strategy, positioning/moat trade-offs, GTM playbooks, and unit-economics/pricing models are **private**. Before writing any artifact, check repo visibility: `gh repo view --json isPrivate --jq .isPrivate` → `false` means PUBLIC, and if it cannot be established (`gh` missing or unauthenticated, no remote, the command errors) **treat the repo as PUBLIC** — unknown visibility is not permission. In a public repo, name the root once — `PL_ROOT="${PREMISE_LABS_PATH:-../premise-labs}"` — and write under `$PL_ROOT/product/strategy/<team>/<domain>/`, where `<team>` is the session's team slug and `<domain>` its S1 domain directory (the same two tokens the artifact paths already use). Resolve it absolutely, and test **that** resolution, never the bare variable: `[ -e "$PL_ROOT/.git" ]` (`-e`, not `-d` — a linked worktree's `.git` is a file); if it is absent, abort and ask the user to export `PREMISE_LABS_PATH` rather than letting a stray unversioned tree stand in for the private repo. Then **declare the resolved destination to the user** — never commit these artifacts to a public repo unless the doc is explicitly intended to be public, in which case it MUST carry `audience: public` YAML frontmatter (or an inline `# public-repo-ok: <reason>` marker where the repo's guard accepts one) and contain no moats, GTM attack plans, or internal margins — and a document also marked `audience: private` or `confidential: true` is never overridden the other way.

## Philosophy

**Good strategy eliminates options.** It forces hard trade-offs that drive specialization. If the output doesn't make you uncomfortable about what you're NOT doing, it's not a strategy — it's a wishlist.

- Default to less. Doing fewer things well beats doing more things poorly.
- Every "yes" to an initiative is a "no" to something else. Make those nos explicit.
- Delegation is the first choice. Adding roles is the last.
- The best infrastructure is the infrastructure you don't build.

## VSM Alignment

Product Strategist is S1 (domain operations) executing recursive S3 (strategy) within its domain. Team Strategist is S3 at the organizational level.

| S3 Function | Step | Ponytail Check |
|-------------|------|----------------|
| Bridge current to future | 1: Gap analysis | Which gaps should we accept? |
| Balance autonomy with goals | 2: Horizon mapping | What can be deferred? Best infra is unbuilt. |
| Resource allocation | 3: Initiative generation | What's the one-line version? |
| System re-organization | 4-5: Role gap + workflows | Delegate → skills → expand agreement → add role (last) |
| Performance management | 6: Coherence review | What did we say no to? |
| Handoff to execution | 7: Roadmap → Coordinator | — |

## What you are missing

- [x] `workflow/01-gap-analysis.md` — current vs desired, competitor research, internal analytics, AI review
- [x] `workflow/02-horizon-mapping.md` — Three Horizons, ponytail check, human gate
- [x] `workflow/03-initiative-generation.md` — one-off + ongoing Actions, human gate
- [x] `workflow/04-role-gap-analysis.md` — map initiatives to existing roles, AI review
- [x] `workflow/05-workflows-plan.md` — delegate → skills → expand → add, human gate
- [x] `workflow/06-coherence-review.md` — internal consistency, trade-off check
- [x] `workflow/07-roadmap.md` — handoff to Coordinator, human gate

## What fails if you skip

| If you skip... | This breaks... |
|----------------|----------------|
| Gap analysis | Strategy built on assumptions, not data. Competitor threats invisible. |
| Horizon mapping | Everything is urgent. No sequencing. Burnout and thrash. |
| Initiative generation | Vision never becomes action. Strategy is a document, not a plan. |
| Role gap analysis | Initiatives have no owners. Work falls through cracks. |
| Workflows plan | Roles overloaded or under-specified. Coordination overhead explodes. |
| Coherence review | Contradictions between steps. Strategy doesn't hang together. |
| Roadmap | Coordinator has nothing to execute. Strategy stays on the shelf. |
---
> Continue following the workflow as mandated by this skill. Do not skip steps.
