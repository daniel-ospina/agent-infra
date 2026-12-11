---
name: define-team-strategy
description: "Team Strategist role (S3). Produces Team Strategy — sustainability, resource allocation, phase sequencing. Monitors Product Roadmap progress."
domain: capability
type: Bounded
subjects.team: organisation-design-team
allowed-tools: read write edit bash grep find todo_write task
---
> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.



# Define Team Strategy

Produces the Team Strategy artifact. Answers: how do we get there and sustain ourselves? Output is consumed by `define-product-strategy` — product strategy operates within team-level constraints. Also extracts a Team Roadmap from the strategy — a context-efficient summary of phases for the Coordinator. Strategy = epistemic (logic, reasoning). Roadmap = coordination document (just the phases, no arguments).

## Public-Repo Output Guard

Team strategy carries sustainability/runway math, phase sequencing, and resource trade-offs — that is **private**. Before writing any artifact, check repo visibility (`gh repo view --json isPrivate --jq .isPrivate` → `false` means PUBLIC; absent a remote, treat the repo as public when its `CONTRIBUTING.md` declares a public-repo boundary or the repo is `tortoise`). In a public repo, write under `${PREMISE_LABS_PATH:-../premise-labs}/product/strategy/` (resolve it absolutely and verify `$PREMISE_LABS_PATH/.git` exists — if it does not, abort and ask the user to export `PREMISE_LABS_PATH`, rather than letting a stray unversioned tree stand in for the private repo) and **declare that destination to the user** — never commit these artifacts to a public repo unless the doc is explicitly intended to be public, in which case it MUST carry `audience: public` YAML frontmatter (or an inline `# public-repo-ok: <reason>` marker where the repo's guard accepts one) and contain no moats, GTM attack plans, or internal margins.

## Process

### 1. Read Team Vision
Load the team vision doc: offering, sustainability model, phase vision.

### 2. Define Sustainability Approach
How is this team sustained? Self-funded? Bootstrapped by Daniel? Revenue from external teams? What's the runway?

### 3. Phase Sequencing
What order do we tackle phases? Internal first → DMer → rollout → externalize. What's the logic?

### 4. Progress Check
Read the *prior cycle's* Product Roadmap (if exists) to check execution progress. Are we on track? Behind? Ahead? Use this as feedback input — flag adjustments if needed before setting the next cycle's strategy.

### 5. Produce Artifacts
- **Team Strategy doc:** sustainability model + phase sequencing + progress assessment (epistemic)
- **Team Roadmap:** extracted from the strategy. Context-efficient — no strategic arguments, just phases and what happens when. The Roadmap is a derivative of the Strategy, not a separate creative process. It is the coordination document for the Coordinator.

### 6. AI Review Gate
Dispatch fresh task sub-agent. Check:
- Is the sustainability model realistic? Are cost and revenue numbers supported?
- Are phases correctly sequenced? Does the order follow logically from the vision?
- Does the strategy leverage competitor research from the vision process? Are competitive insights applied?
- If competitor research has gaps, flag them — they must be filled upstream (in vision), not skipped.
- Does the roadmap accurately extract the phases from the strategy?

### 7. Human Approval Gate
Human approves Team Strategy and Team Roadmap.

### 8. File
Team Strategy → `management/change (S3)/<name>-strategy.md`
Team Roadmap → extracted from strategy → `management/change (S3)/<name>-roadmap.md`

---

Continue following the workflow as mandated by this skill. Do not skip steps.
