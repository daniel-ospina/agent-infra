#!/usr/bin/env bash
# tortoise-graph.sh — the ONE way a lane reads and writes the HOSTED Tortoise graph.
#
# WHY THIS EXISTS. The owner's mandate (2026-11-02): every agent checks the graph before it
# researches, confirms direction in the graph before it is dispatched, and logs what it learns
# after it is done — "so we can stop re-discovering the same thing 10 times". A mandate that
# needs a 40-line python preamble per lane does not get obeyed; this is the primitive it needs.
#
# WHY NOT THE MCP SERVER. An env-expanded `Authorization: Bearer …` header in the pi MCP entry
# (`${TORTOISE_MCP_API_KEY}` — the standard name) expands to
# EMPTY in a long-lived pi process started before the key existed, so the connection fails
# "Unauthorized: invalid or missing Bearer token" — measured 2026-11-02 on a fleet cell that
# CARRIES the key, while that same key authenticated a direct POST with HTTP 200 (the endpoint
# answers 401 without it, and advertises 69 tools — measured 2026-11-04, and the count moves with the
# surface, so date it rather than trusting it).
# The endpoint, the key and the tools are all healthy; only the client-side plumbing is stale.
# Not reproducible on a cell without the key — there this script exits 3 GRAPH-UNREACHABLE(NO-KEY).
# This script therefore reads the key at CALL time, from the live environment.
#
# USAGE
#   tortoise-graph.sh health
#   tortoise-graph.sh search 'attestation staleness' [--type event]  # text search (what is already known)
#   tortoise-graph.sh get <point-id> [--type event]                  # read one node (default type: point)
#   tortoise-graph.sh evidence 'MEASURED: …' [--to ID] [--pred <meaning>]
#   tortoise-graph.sh decision 'DECIDED: …' [--to OPTION_ID] [--pred selectedIn|consideredIn]
#   tortoise-graph.sh stats                                 # kind counts
#
# FLAGS: `--` ends the flags — everything after it is TEXT, dashes included. A dash-led token that is
#        not an exact flag is refused (exit 2), never folded into the claim or the query: `-to`,
#        `---to` and `--prd` used to join the TEXT while the edge was never written, at exit 0.
#
# WHAT IT WRITES (tortoise docs/ONTOLOGY.md §5 — the canonical kinds, NOT the verb names):
#   evidence → a Point with `pointKind: "statement"`, linked with the PREDICATE AS THE RELATION
#              (any meaning the door folds — supports/refutes/mutually*, addresses/causes/dependsOn/
#              hasPart/produces — plus the retired `opposes`), `operator=true`, no `semantics` and no
#              `direction`: the link door derives the mechanism (IMPL/NAND) and the direction from the
#              meaning itself (§8), so the client has no opinion to get wrong. A meaning §8 gives NO
#              mechanism (`related`/`transacts`/`ownedBy`/`managedBy`/`realises`/`serves`/`access`) is
#              refused, not guessed — a structural edge is not a finding. Two of the seven are NOT
#              writable by the plain-edge door the other five get: `access` carries a QUALIFIER no
#              generic door can supply, and `transacts` is absent from the writer's own predicate set
#              (`_VALID_EDGE_PREDICATES`), so both land on a relation RECORD, never on this verb.
#              `--pred` only
#              describes the EDGE, so it is inert without `--to` (the point is written unlinked).
#   decision → an `:Event {eventKind: "decision", status: "live", startedAt}`, linked
#              `(option)-[:selectedIn]->(decision)` by default (or `--pred consideredIn` for the menu);
#              ⛔ a `selectedIn` link CONCLUDES the decision: the server stamps `endedAt` as it records
#              the selection, so omit `--to` to record a decision that has selected nothing yet.
#              any other STRUCTURAL `--pred` (produces, about*, …) runs `source -> target` — EXCEPT
#              `performs`/`participatesIn`, which ONTOLOGY §3.5/§3.6 rule `Subject -> Event`; a decision IS an
#              `:Event`, so those run `--to operand -> decision`, the same direction as the pair.
#              `--pred` is validated BEFORE anything is written, so a refused call creates NO node:
#              an EPISTEMIC predicate (supports/refutes/mutuallySupportive/mutuallyExclusive/opposes) is
#              `REFUSED(DECISION-LINK)` — a reason never hangs off a decision (tortoise#15147 §4) — and
#              so is a predicate the link door cannot write (e.g. `aboutPoint`, which only the
#              about-edge writer accepts), because that link would fail AFTER the Event existed — and
#              so is `references`, whose §3.4 direction is `Source -> Event`: only a SOURCE references,
#              so this verb (which builds every edge FROM the operand) would store it inverted.
#              Write that one from the source side: `from_id=<source>, to_id=<decision-event-id>`.
#              ⛔ AND THIS VERB DOES NOT CHECK ENDPOINT *KINDS*. Direction IS policed (the exceptions
#              above); kind is not — `decision --pred memberOf --to <subject>` writes
#              `(decision)-[:memberOf]->(subject)`, a pair no ONTOLOGY §3 row declares, because §3.2
#              concedes aboutAction's "endpoints are whatever the resolver finds" and §3.6 records the
#              same boundary for `ownedBy` as an ACCEPTED RESIDUAL ("no code validates endpoint kinds
#              by semantics … reported, not enforced"). Read §3 for the pair, not this usage text.
#
# EXIT CODES: 0 ok · 2 usage · 3 graph unreachable / not configured (NEVER a silent skip) · 4 tool error
#             (4 also covers a 2xx that carries no result — an empty answer is never read as OK)
#
# ⛔ Read the skill before you WRITE: ~/.pi/agent/skills/how-to-use-tortoise/SKILL.md
#    A finding needs a NUMBER or a SOURCE — "tests are slow" is not a finding, "98.01 s of which
#    42.23 s is one test" is. Keep points atomic: one claim per point.

set -uo pipefail

# TORTOISE_MCP_API_KEY FIRST: it is the STANDARD name (`skills/research/SKILL.md`: "The credential is
# the standard variable TORTOISE_MCP_API_KEY; TORTOISE_API_KEY is the legacy compat alias", measured
# identical, Bearer -> 200) and the name the committed `.mcp.json` expands, so a box that resolves
# the MCP also resolves this script. The legacy `TORTOISE_API_KEY` is still accepted SECOND, so a
# box provisioned under the old name keeps working — but it is the fallback, never the preference:
# a box carrying only the alias needs the one-line alias to use the MCP at all, and reading the
# standard name first keeps the two paths in step (agent-infra#3374).
KEY="${TORTOISE_MCP_API_KEY:-${TORTOISE_API_KEY:-}}"
SCOPED_KEY="${TORTOISE_AGENT_INFRA_API_KEY:-}"
URL="${TORTOISE_API_URL:-https://api.premiselabs.co}"
EP="${URL%/}/mcp/"

# Repo-scoped routing (#5127): a checkout's .tortoise.json pins its graph; an
# agent-infra checkout prefers TORTOISE_AGENT_INFRA_API_KEY (graph-bound to the
# Agent Infra graph) when set, otherwise the workspace key with narrowing
# headers + explicit graph. The Python client resolves the route from the CALLER
# cwd (never from this farmed script's location) and fails CLOSED before any
# request when the route is missing/malformed/conflicting.
if [ -z "$KEY" ] && [ -z "$SCOPED_KEY" ]; then
    echo "GRAPH-UNREACHABLE(NO-KEY): none of TORTOISE_AGENT_INFRA_API_KEY, TORTOISE_MCP_API_KEY or TORTOISE_API_KEY is in this process's environment." >&2
    echo "  remedy: put the hosted key in ~/keys.env (mode 600) as TORTOISE_MCP_API_KEY (the launcher" >&2
    echo "          sources it) and, for agent-infra, provision the Agent Infra graph-bound key as" >&2
    echo "          TORTOISE_AGENT_INFRA_API_KEY; alias a legacy-only box with:" >&2
    echo "          export TORTOISE_MCP_API_KEY=\"\$TORTOISE_API_KEY\" (#5153)." >&2
    echo "  Do NOT silently fall back to another graph." >&2
    exit 3
fi

export TORTOISE_GRAPH_EP="$EP" TORTOISE_GRAPH_KEY="$KEY"
exec python3 "$(dirname "$0")/tortoise_graph_client.py" "$@"
