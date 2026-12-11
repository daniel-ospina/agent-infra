# Strategy Builder — Context Management

> Referenced by: `workflow/01-mode-and-setup.md` (progressive commit), `workflow/02-full-build-frameworks.md` (session boundaries).

---

## Progressive Commit Protocol

After each phase boundary: `git add "$STRATEGY_DIR" && git commit -m "docs(strategy): Phase N complete — [brief description]"`

⛔ **When the guard redirected `$STRATEGY_DIR` into the private `premise-labs` checkout, the commit belongs to THAT repo** — re-derive it in the SAME tool call, because that line runs later, in a fresh shell where the guard's variables no longer exist (`git -C ""` silently targets the CURRENT repo; `"$STRATEGY_DIR"` is empty under `set -u`):

```bash
PL_ROOT="${PREMISE_LABS_PATH:-../premise-labs}"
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
Read ALL artifacts (strategy/product docs live in the eldato repo — fetch: `gh api repos/daniel-ospina/eldato/contents/<path> --jq .content | base64 -d`):
- $STRATEGY_DIR/strategy.md
- $STRATEGY_DIR/philosophy.md
- $STRATEGY_DIR/experiments.md
- $STRATEGY_DIR/earned_secrets.md
- $RESEARCH_DIR/YYYY-MM-DD-full-build.md (latest research dump)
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
