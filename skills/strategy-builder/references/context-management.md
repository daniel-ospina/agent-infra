# Strategy Builder — Context Management

> Referenced by: `workflow/01-mode-and-setup.md` (progressive commit), `workflow/02-full-build-frameworks.md` (session boundaries).

---

## Progressive Commit Protocol

After each phase boundary, commit both the strategy outputs and the research dump (re-deriving paths in the SAME bash tool call, since shell variables from setup do not persist across calls):

- **Private repo (in-repo layout):**
```bash
TEAM="${TEAM:-eldato-app-team}"; DOMAIN="${DOMAIN:-product}"
git add "docs/teams/$TEAM/domains (S1)/$DOMAIN" "docs/09_strategy/research" && \
  git commit -m "docs(strategy): Phase N complete — [brief description]"
```

- **Public repo (redirected to private `premise-labs`):** ⛔ **The commit belongs to the `premise-labs` repo** — test `[ -e "$PL_ROOT/.git" ]` and resolve `STRATEGY_DIR` in the same call (`git -C ""` silently targets the current repo):
```bash
PL_ROOT="${PREMISE_LABS_PATH:-../premise-labs}"
[ -e "$PL_ROOT/.git" ] || { echo "ABORT: no private checkout at $PL_ROOT — export PREMISE_LABS_PATH=<path to the premise-labs clone>"; exit 1; }
STRATEGY_DIR="$(cd "$PL_ROOT" && pwd -P)/product/strategy/<team>/<domain>"
git -C "$PL_ROOT" add "$STRATEGY_DIR" && git -C "$PL_ROOT" commit -m "docs(strategy): Phase N complete — [brief description]"
```

Never stage an out-of-tree `premise-labs` path from inside a public repo: it either fails, or commits the research dump into the wrong tree.

This is documentation, exempt from `commit-workflow`. Direct commits are appropriate.

**Core rule:** If context crashes, the last committed phase is always recoverable.

---

## Session Boundaries

| Session | Phases | Output |
|---|---|---|
| 1 | 1-2 | Philosophy + frameworks + customer definition |
| 2 | 3-3.5 | JTBD mapping + competitor intelligence |
| 3 | 4-5 | Competition + value prop + differentiators + pitch derivation |
| 4 | 6-7 | Experiments + coherence review |
| 5 | 8-9 | Pitch assessment + retrospective |

**Adaptive:** Simple → merge sessions. Complex → split phases into separate sessions.

---

## Session Handoff

When ending a session:
1. Ensure all outputs written to disk + committed
2. Provide exact resume prompt:

```
Continue strategy-builder in [mode] mode.
Read ALL artifacts (in-repo for private repos, or from the redirected private `premise-labs` checkout when started from a public repo):
- <resolved $STRATEGY_DIR>/strategy.md
- <resolved $STRATEGY_DIR>/philosophy.md
- <resolved $STRATEGY_DIR>/experiments.md
- <resolved $STRATEGY_DIR>/earned_secrets.md
- <resolved $RESEARCH_DIR>/YYYY-MM-DD-full-build.md (latest research dump)
Resume from Phase [N]. Previous session completed through Phase [N-1].
[Any specific context]
```

---

## Subagent Usage

- Parallel research queries (3-5 agents on different topics simultaneously) — the group shares ONE `web_search` budget of 2 calls in flight (not 2 per agent); stagger them so the aggregate stays within the `research` skill's Step 3 bound
- Adversarial review (sequential: attacker → defender → synthesizer)
- Competitor intelligence mining (1 agent per competitor) — the per-competitor agents share ONE aggregate budget of 2 external searches in flight, not 2 each
- Clean room VP comparison (2 agents independently) — same aggregate budget of 2 in flight across both agents

All subagents must read relevant strategy.md sections before starting, append to research dump, return structured outputs.
