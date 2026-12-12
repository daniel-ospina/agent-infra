> **Step 1/6** | ← requires: nothing (entry point) | → next: Step 2 (full build) or Step 6 (incremental/review)

# Mode Detection & Setup

## Announcement

Announce at start: "I'm using the strategy-builder skill. Pi uses DeepSeek v4 Pro by default. For complex reasoning, dispatch sub-agents via the task tool."

Design doc: `docs/teams/eldato-outreach-team/domains (S1)/growth/2026-03-14-strategy-framework-design.md` (eldato repo — fetch: `gh api repos/daniel-ospina/eldato/contents/<path> --jq .content | base64 -d`)

---

## Mode Selection

At start, read existing artifacts and determine mode:

1. **Full Build** — `strategy.md` has empty/template sections (or doesn't exist) → full build
2. **Incremental Update** — strategy.md is populated + user has new data to integrate → incremental
3. **Review Secrets** — user wants to review `earned_secrets.md` patterns without new data → review
4. **Partial Rebuild** — strategy.md is populated but user wants to redo specific phases → ask which phases, run only those + coherence review at end

If mixed (some sections populated, others empty), ask:

> "Which mode? (a) Full build from Phase 1, (b) Skip to Phase N — these sections look populated: [list], (c) Incremental update with new data, (d) Review earned secrets"

---

## When to Use

- **Full Build:** First-time strategy creation or major strategy overhaul
- **Incremental Update:** After a batch of customer discovery calls, experiment results, or significant market learning
- **Review Secrets:** Standalone pattern recognition on accumulated earned secrets
- **Partial Rebuild:** Redo specific phases while keeping the rest intact

## When NOT to Use

- Product feature planning → use `epic-workflow`
- Individual issue scoping → use `issue-scoping`
- Content creation → use `content-strategy-agent`
- Translating strategy into executable pitch components → use `strategy-to-pitch-components` (see #1064)

---

## Artifacts

All output is written to disk at phase boundaries. Conversation history is secondary to files. *(Artifact paths below use the eldato repo layout — `docs/teams/eldato-app-team/domains (S1)/...`. Fetch existing docs: `gh api repos/daniel-ospina/eldato/contents/<path> --jq .content | base64 -d`.)*

⛔ **Public-repo output guard — resolve `STRATEGY_DIR` BEFORE the first `mkdir -p`** (the skill's Public-Repo Output Guard). Visibility: `gh repo view --json isPrivate --jq .isPrivate` → `false` is PUBLIC; if it cannot be established (`gh` missing or unauthenticated, no remote, error) **treat the repo as PUBLIC**. Note the root is named once and *that* is tested — testing the bare variable would expand to `/.git` whenever `PREMISE_LABS_PATH` is unset, i.e. exactly the default it offers.

```bash
PL_ROOT="${PREMISE_LABS_PATH:-../premise-labs}"
IS_PUBLIC=1
if command -v gh >/dev/null 2>&1; then
  [ "$(gh repo view --json isPrivate --jq .isPrivate 2>/dev/null)" = "true" ] && IS_PUBLIC=0
fi
# Defaults keep the in-repo (safe) path working with NO environment set up front;
# the public branch additionally segments by team/domain inside premise-labs.
TEAM="${TEAM:-eldato-app-team}"; DOMAIN="${DOMAIN:-product}"
if [ "$IS_PUBLIC" = "1" ]; then
  [ -e "$PL_ROOT/.git" ] || { echo "ABORT: no private checkout at $PL_ROOT — export PREMISE_LABS_PATH=<path to the premise-labs clone>"; exit 1; }
  STRATEGY_DIR="$(cd "$PL_ROOT" && pwd -P)/product/strategy/$TEAM/$DOMAIN"
  RESEARCH_DIR="$STRATEGY_DIR/research"
  echo "PUBLIC repo — strategy artifacts go to $STRATEGY_DIR (private premise-labs). Reply if that is wrong."
else
  # Byte-for-byte the pre-existing in-repo layout by default (DOMAIN=product), while honoring an explicit DOMAIN override.
  STRATEGY_DIR="docs/teams/$TEAM/domains (S1)/$DOMAIN"
  RESEARCH_DIR="docs/09_strategy/research"
fi
echo "STRATEGY_DIR=$STRATEGY_DIR  RESEARCH_DIR=$RESEARCH_DIR"
mkdir -p "$STRATEGY_DIR" "$RESEARCH_DIR"
```

A doc that is intentionally public MUST carry `audience: public` YAML frontmatter (or an inline `# public-repo-ok: <reason>` marker where the repo's guard accepts one) — and a doc also marked `audience: private` or `confidential: true` is never overridden the other way.

| Artifact | Path | Purpose |
|---|---|---|
| Philosophy | `$STRATEGY_DIR/philosophy.md` | Identity/ethos (VSM System 5) |
| Strategy | `$STRATEGY_DIR/strategy.md` | Comprehensive GTM strategy (VSM System 4) |
| Experiments | `$STRATEGY_DIR/experiments.md` | Experiment tracker |
| Earned Secrets | `$STRATEGY_DIR/earned_secrets.md` | Field insights + field notes |
| Research Dump | `$RESEARCH_DIR/YYYY-MM-DD-<mode>.md` | Raw research preservation |

---

## Strategy Document Structure

The `strategy.md` document uses this section order. §2 is the first section readers encounter; the Frameworks Reference is an appendix at the end.

```
§2. Customer Definition
§3. Jobs to Be Done
§4. Competition Analysis
§5. Value Proposition
§6. Differentiators
§7. Pitch Components Derivation
Appendix A. Frameworks Reference (produced by Phase 1)
```

Phase 1 still produces the Frameworks Reference — it is written into the appendix rather than as §1.

---

## Routing

| Mode | Go to Step |
|---|---|
| Full Build | `workflow/02-full-build-frameworks.md` |
| Incremental Update | `workflow/06-incremental-review.md` |
| Review Secrets | `workflow/06-incremental-review.md` |
| Partial Rebuild | Ask which phases, run those + coherence review |

---

## Required Reading

Before any research or drafting, the agent must read:
- `references/protocols.md` — confidence tiers, research protocol, adversarial review, clean room comparison, human gate protocol, key principles, common mistakes
- `references/context-management.md` — progressive commit, session boundaries, handoff, subagent usage
