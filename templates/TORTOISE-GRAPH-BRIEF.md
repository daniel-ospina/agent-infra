# TORTOISE GRAPH BRIEF — read the graph BEFORE you derive, write it AFTER you learn

> ⛔ CANONICAL FILE: `templates/TORTOISE-GRAPH-BRIEF.md` in `daniel-ospina/agent-infra`, installed to
> `~/.pi/agent/state/TORTOISE-GRAPH-BRIEF.md` on EVERY box by `pi-bootstrap/setup.sh` (Mac) and
> `pi-bootstrap/cell-install.sh` (cmux cell) — the same `state_doc_srcs_rel` declaration and read-back
> `cmp` that deliver `LANE-BRIEF-PREAMBLE.md` (agent-infra#4319's mechanism, second entry, no second
> mechanism). **Edit the REPO copy**: a box-local edit is overwritten on the next install (a differing
> copy is first kept as `TORTOISE-GRAPH-BRIEF.md.bak-bootstrap`, loudly).
>
> **PROVENANCE — read this before you trust a line below.** Until this file existed, the brief lived ONLY
> as hand-authored state on individual boxes and had no source of truth on any box (`mandate-preflight.sh`
> reported it `MISSING` on 4 of 5 cells, silently at the point of use). No copy of that hand-authored text
> was recoverable, so **this is not a transcription of it**: every claim here is derived from a shipped,
> checkable source named inline — `AGENTS.md` (the mandate), `skills/research/SKILL.md` (the error-code
> table and the two superseded lines), `skills/how-to-use-tortoise/SKILL.md` (write semantics), and
> `~/.pi/agent/scripts/tortoise-graph.sh` (the verbs and exit codes, read from its own header). ⛔ Nothing
> is invented to fill a gap: where the old text carried something no in-tree source records, this file
> **names the gap** (§7) instead of manufacturing authority for it.

## 1. The mandate (owner ruling, 2026-11-02)

Three moments, every lane, every task large enough to research — *"so we can stop re-discovering the same
thing 10 times"*:

1. **READ before you research.** Search the graph for the task's own words before searching anywhere else.
   A root already in the graph is not re-derived.
2. **CONFIRM DIRECTION** before you dispatch or start building — create/link the point that says what the
   task is for, *unless a very recent point for the same task already does* (same task, days not months).
3. **WRITE after you finish** — the measurement, the refutation, the root cause, the dead end.

## 2. Reach it — the fleet route first

```bash
bash ~/.pi/agent/scripts/tortoise-graph.sh health          # is the graph up
bash ~/.pi/agent/scripts/tortoise-graph.sh search 'attestation staleness'
bash ~/.pi/agent/scripts/tortoise-graph.sh get <point-id>
bash ~/.pi/agent/scripts/tortoise-graph.sh evidence 'MEASURED: …' [--to ID] [--pred supports]
bash ~/.pi/agent/scripts/tortoise-graph.sh decision 'DECIDED: …' [--to OPTION_ID]   # --to = the option it CHOSE; a selection CONCLUDES the decision
bash ~/.pi/agent/scripts/tortoise-graph.sh stats
```

**PREFER THE CLI ON A FLEET BOX.** The MCP entry's `Authorization` header is env-expanded by the pi
process, so in a long-lived process started before the key existed it expands to EMPTY and every call
fails `Unauthorized: invalid or missing Bearer token` (measured 2026-11-02 on a cell that CARRIES the
key). The CLI reads the key **at call time**. Same tools underneath.

**MCP route:** the `tortoise` entry ships `lazy: true` (#3374) — run **`mcp_load tortoise`** once per
session before any `mcp__tortoise__*` call, or the tool does not exist. Endpoint
`https://api.premiselabs.co/mcp/`; credential `TORTOISE_MCP_API_KEY` — **the standard name is the only one
the MCP client resolves** (pi's client reads `process.env[NAME]` verbatim; it has no alias mapping). The
legacy alias `TORTOISE_API_KEY` is accepted by the **shell client only**, as a fallback, never a preference.

**`scripts/tortoise-graph.sh`** (repo-relative) exists only where `scripts/` resolves to the agent-infra
scripts tree. `~/.pi/agent/scripts/tortoise-graph.sh` is the farmed path and always exists on a box that
ran either installer.

## 3. Exit codes — never a silent skip

| code | meaning |
|---|---|
| `0` | ok |
| `2` | usage (unknown verb — the mutations below have **no** CLI verb) |
| `3` | graph unreachable / not configured — `GRAPH-UNREACHABLE(NO-KEY)` names the missing variable |
| `4` | tool error — **also** covers a 2xx that carries no result: an empty answer is never read as OK |

## 4. HTTP codes — read the polarity, not the vocabulary

**`HTTP 200` is the only pass.** `401` = the key was empty or rejected (the only credential fix). `402` =
quota. **`504` = server wait-budget, NOT auth — retry once**; if it 504s again the query **did not run**
(record it as not returned, never as "the graph holds nothing"). `HTTP 000` = no response at all — read
curl's exit code: `3` = malformed URL, `28` = timed out, `6`/`7` = DNS/connect (all "did not run").

⛔ **A miss is not a finding.** Zero hits is a statement about your **query** — re-query in the domain's
own vocabulary (a synonym, a subsystem name, an issue number) before concluding the graph holds nothing.
An **empty MCP result is MEANINGLESS** (it means a 401 or a 504), and neither is evidence the graph is
empty. A query that did not run is never counted as a miss.

## 5. ⛔ SUPERSEDED LINES — do not follow these, even if an older copy of you carries them

Recorded in `skills/research/SKILL.md` (agent-infra#4319), which is where the correction lives:

- **Read recipe #1 — `/v1/context?q=…` — is wrong as taught.** It takes **no query filter**, and its rows
  are a digest: **a row is never a hit, so its absence is never a miss**. Use `/v1/search` (the CLI's
  `search`) for hits; its `.truncated` means `<n>` is a **page**, so write `≥<n>` and narrow the query.
- **The "`TORTOISE_API_KEY` is EMPTY / a token swap 401s" credential note is wrong.** The alias is
  populated and identical; the real MCP-path gap is the standard name being unset. A credential fault is
  proven by a **`401`** on the read — a `402`, a `5xx` or a `504` leaves the credential question **open**.

## 6. Write — one claim per point, and a finding needs a number or a source

⛔ **Read `skills/how-to-use-tortoise/SKILL.md` in full before ANY write** (it holds the edge semantics —
IMPL vs NAND, mitigations, supersession cleanup, the `sourceKind` taxonomy, the delete-preview token). It
is the write authority; this brief is the read/route authority and does not restate it.

- **One claim per point.** A point that carries two claims cannot be refuted cleanly.
- **A finding needs a NUMBER or a SOURCE.** `tortoise-graph.sh evidence` refuses one with no digit:
  "tests are slow" is not a finding, "98.01 s of which 42.23 s is one test" is.
- **Mutations have no CLI verb** — use the MCP tool (`tortoise_create_entity`, `tortoise_link_entities`,
  `tortoise_supersede_knowledge`, `tortoise_delete_knowledge`, …) or the SDK. The CLI covers `health`,
  `search`, `get`, `stats`, `evidence`, `decision`; anything else exits `2`.
- **`tortoise_delete_knowledge` is two calls** — the first returns a preview plus a short-lived
  `confirmation` token bound to that id; without the token **nothing is deleted**.

## 7. When the graph does not answer — state it, and never switch

- **Unreachable ⇒ say so out loud** — `GRAPH-UNREACHABLE(<cmd + error>)` — and continue the task. Never
  silently switch to another graph (a local graph is not a substitute: a lane reading a different graph
  reaches an answer nobody else can reproduce), and **never silently skip the write** (an unwritten
  learning is the re-discovery this file exists to stop).
- **The key is absent ⇒ report it.** Do not fall back to another credential, another endpoint or a local
  database; the remedy is `~/keys.env` (mode 600) plus the alias line `skills/research/SKILL.md` gives.
- **Quota-exhausted writes are a real, measured state** (the hosted account's `graph_storage` allowance
  can be closed while READS still work): a refused write is reported as `not written — <attempted write>
  → <result observed>`, never as done and never as "nothing to write".

**⛔ THE GAP THIS FILE NAMES RATHER THAN FILLS.** The tortoise `AGENTS.md` skill table describes the old
brief as carrying *"URI, node ids, read/write recipes, the 8 trap rules"*. The **read/write recipes and
the URI are here** (§2–§6, sourced). The **node ids** and the **trap-rule list** are NOT: no recoverable
copy existed, and inventing eight rules and stamping them "canonical" is exactly the defect this file
replaces. Where you need a trap rule, take it from the authority that is checkable — `AGENTS.md`'s GRAPH
IS MANDATORY section, `skills/how-to-use-tortoise/SKILL.md`, the CLI's own header
(`~/.pi/agent/scripts/tortoise-graph.sh`), and the graph itself (`search 'trap'`).
