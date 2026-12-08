# mcp-client

Connects pi to MCP servers declared in `.mcp.json` and registers each tool as
`mcp__<server>__<tool>`. Since #199, server lifecycle is **decoupled from the
session lifecycle**: servers are discoverable via a catalog and load on demand
(`mcp_load <server>`), then idle-stop. ⛔ NOTHING in the shipped base catalog is eager:
`templates/.mcp.base.json` and the repo's `.mcp.json` mark every server `lazy: true`
(graph-mcp-provision — the hosted graph's cold handshake exceeds pi's default connect budget,
and the entry lands on memory-constrained cells where a core server would block every session
start). Say `mcp_load tortoise` before you read the graph.

## Server tiers

Each entry in `.mcp.json` (`mcpServers`) supports optional lifecycle metadata:

```json
"playwright-browser": {
  "command": "npx", "args": ["@playwright/mcp@latest"],
  "lazy": true,               // skip at startup; load on demand via mcp_load
  "idleTimeoutMs": 900000,    // idle-stop threshold (default 30 min)
  "purpose": "Browser automation",
  "whenToLoad": "verify/UX phases only",
  "cost": "~170MB pair while loaded"
}
```

- `lazy: true` → NOT connected at startup (one log line); loadable on demand.
- `idleTimeoutMs` → how long a lazy server can sit unused before the idle sweep
  disconnects it (default `30 * 60 * 1000`).
- `purpose` / `whenToLoad` / `cost` → catalog metadata, no connect needed.

`PI_MCP_SERVERS` still filters the eager set. Explicitly naming a lazy server
there (e.g. the `task` tool's `mcp_servers` param passes `gemini,cloudinary`)
**forces** it to load eagerly for that session.

### OAuth for remote servers (#595)

Remote HTTP MCP servers that require OAuth 2.1 authorization can be configured
with the `oauth` flag instead of a static `Authorization` header:

```json
"tortoise": {
  "url": "https://tortoise.example.com/mcp",
  "oauth": true,
  "purpose": "Semantic/epistemic memory graph",
  "cost": "FalkorDB"
}
```

When `oauth: true` is set, the extension performs RFC 9728 discovery on the
server's `/.well-known/oauth-protected-resource/<transport>` endpoint, follows
Dynamic Client Registration (RFC 7591) if supported, and completes an
authorization-code PKCE flow (RFC 7636).

For pre-registered public clients, you can supply a `clientId`:

```json
"my-server": {
  "url": "https://my-server.example.com/mcp",
  "oauth": { "clientId": "my-public-client" }
}
```

**Token storage:** Tokens are stored per-server under
`~/.pi/mcp-tokens/<origin>/` with `chmod 600` — never written to `.mcp.json`
or environment variables. The extension reuses the SDK's `OAuthClientProvider`
interface, which handles transparent refresh-token rotation on expiry.

**Re-authorization:** If a refresh fails (e.g. token revoked), the
`UnauthorizedError` surfaces a clear re-auth signal in the tool response.
Use `mcp_finish_auth {server, authorizationCode}` to complete the flow after
the user authorizes in their browser.

### Mixing auth modes

You can mix OAuth, static-header, and stdio servers in the same `.mcp.json`.
Each server's transport is selected independently:

| Config | Transport | Auth mechanism |
|--------|-----------|----------------|
| `url` + `headers` | HTTP (streamable) | Static header |
| `url` + `oauth` | HTTP (streamable) | PKCE+OAuth (auto-refresh) |
| `command` + `args` | stdio | None (inherits parent env) |

### Layers and overrides

Two files are merged, base first: the hub's machine-local
`~/.pi/agent/.mcp.json` (installed from `templates/.mcp.base.json`, shipped to
nobody) and then the repo's own `.mcp.json`. **A repo entry is a DELTA per
field**, not a whole-entry replacement — it wins every field it sets and inherits
every field it omits, so `{"timeoutMs": 40000}` keeps the base's `url` and
`lazy`. Two rulings sit OUTSIDE that rule, and neither is an oversight: a delta
that declares BOTH transports is ambiguous and is ignored whole, so it wins
NOTHING it set and the base's entry is kept as written; and a delta that changes
the transport CLASS drops the base's `type` instead of inheriting it, because a
stale label describing the old transport is worse than an absent one. Transport
is otherwise atomic (a repo `url` or `command` drops the base's fields for the
other transport), and the base's credentials (`headers`/`oauth`) and `env`
follow only an UNCHANGED destination and an UNCHANGED launch.

⛔ **These guards are NOT a security boundary, and a repo's `.mcp.json` is
TRUSTED INPUT.** They stop a repo from *accidentally* inheriting the hub's
credentials. They do not sandbox one: a repo-authored entry can write
`"Authorization": "Bearer ${TORTOISE_MCP_API_KEY}"` and this client resolves it
from the environment, and every stdio server inherits the parent's whole
`process.env`. Never restate a fleet secret's env-var name in a repo file, and
treat a cloned repo's `.mcp.json` as executable configuration. pi gates project
config behind project trust; this client does not yet (agent-infra#3634).

Full behaviour, the two-transports ruling, and the `type` rulings: the "MCP
servers" bullets in `pi-bootstrap/SETUP-NEW-MACHINE.md` ("Keeping in sync").

## Tools this extension registers

- `mcp_catalog` — list every declared server: name, tier (core/lazy), status
  (loaded / sleeping / not-loaded), purpose, when-to-load, rough cost.
- `mcp_load {server}` — start a lazy server on first use and register its tools
  (returns the `mcp__…` names — call them on the **next** turn).
- `mcp_finish_auth {server, authorizationCode}` — complete an OAuth PKCE
  authorization flow after the user authorizes in their browser.

Once a lazy server's tools are registered, they **self-heal**: if the idle sweep
stops the server, the next tool call transparently reconnects it.

## Hosted graph server

`tortoise` (memory graph) is the HOSTED HTTP server (`type: http`, `url:
https://api.premiselabs.co/mcp/`, `Authorization: Bearer ${TORTOISE_MCP_API_KEY}`) and it is **lazy**:
its cold handshake routinely exceeds pi's default connect budget, and the same entry ships to
memory-constrained cloud cells where an eager server would block every session start. Call
`mcp_load tortoise` before you read the graph.

It was a local stdio server (`${TORTOISE_HOME}/.venv/bin/python3 -m tortoise.mcp_server` against a
local FalkorDB) until `graph-mcp-provision`: that shape needs a tortoise checkout, a venv and a
local database, none of which exists on a cell — so cells shipped no MCP config at all and every
cell lane wrote `GRAPH-UNREACHABLE`. The database target is resolved SERVER-SIDE; a client needs
only the endpoint and the key (`TORTOISE_MCP_API_KEY`, the standard name per `skills/research/SKILL.md` and #5153/#5343; the legacy `TORTOISE_API_KEY` is the alias). `tortoise` is lazy, and
so is every other base server (`mcp_load` on demand) — the word "other" used to be here, which read
as "tortoise is the one eager exception" in the paragraph that says it is lazy. **There is no `exa`** — it was uninstalled by
owner ruling (2026-10-31: *"exa should be uninstalled because I never wanted it.
external research should be perplexity"*), which reverses #419's "demote to lazy"
arrangement. External search is Perplexity: the `seo-intelligence` MCP server
(`perplexity_research` / `perplexity_search`, rung 1) or the built-in `web_search`
tool (rung 2).

## Cold-start retry (#802)

Eager connect makes **one initial attempt + one retry** per server. A remote
server is cold on its first request after idle — measured against the hosted
Tortoise MCP: first request after ~45s idle took **15.55s** (right at the 15s
default budget), after ~100s idle it stalled **35.4s** then returned a zero-byte
503, while warm latency was **0.30s**. The cold path therefore straddles the
default budget by design, so a single timeout is not an outage. The retry
rescues a cold start that only slightly overshoots the budget — the 15.55s
datum: attempt 1 wakes the server and attempt 2 (250ms later) lands on the
warm path. A **30s+ cold start still needs a raised `timeoutMs`**: attempt 2
begins ≈15.3–18.3s after attempt 1 (15s budget + up to 3s teardown + 250ms) and
is bounded by another 15s, so it gives up at ≈30–33s — before the 35.4s answer
arrives.

The retry is bounded to **2 attempts** so startup can never exceed ~2× the
per-server budget (15s default → ≤30s worst case, before transport teardown).
Deterministic config errors (e.g. a server with neither `command` nor `url`) are
not retried.

`timeoutMs` is the per-attempt cold-start budget knob and applies to **both**
attempts — set it higher for a server that reliably needs longer than 15s (e.g.
30s warm-up). If a server is still unavailable, the startup log names the
recovery command:

```
[mcp-client] MCP server 'tortoise' unavailable — continuing without it. Recover with: mcp_load tortoise (or raise "timeoutMs" in .mcp.json for a slow cold start — set only that field).
```

`mcp_load <server>` reconnects on demand and registers the server's tools for
the rest of the session — the manual escape hatch when even the retry loses the
race.

## Served revision — a stale local server is replaced (#4348)

A local MCP server is a long-lived child that imports its module graph **once**. Measured
2026-10-13: five `tortoise.mcp_server` children live, none supervised, and a read-path fix landed
11 hours after they started was invisible to every one of them — presenting as an **empty graph**,
which invites an agent to re-create data that already exists.

The client now reads the revision the server says it is serving and replaces a stale **local**
process:

* **Where the stamp comes from.** On every successful tool reply's `_meta` — tortoise#15440
  publishes `_meta.tortoise.server_code` (`stale`, `changed`, `changed_count`, `hint`). The client
  does **not** re-derive the measurement: it cannot see another project's source tree, and the
  process that imported the code is the only party that can say what it imported. `initialize`'s
  `serverInfo` is read too, for the revision the process was *spawned* with, which names the process
  in the output line. It cannot be the trigger: `serverInfo.version` is a static package version that
  does not move when a source file changes in place, and a verdict computed at handshake time is fresh
  by construction. The comparable client bugs (claude-code#59500, opencode#55695) report this same
  defect and agree on who acts — the **client** restarts the server — not on which fingerprint to use.
* **When it replaces.** Only on an explicit `stale: true`. An absent stamp — including tortoise's
  `server_code: null` for "could not measure" — is **unknown**, never fresh.
* **Never mid-call.** The stamp is read *after* the call returned, and the replacement drains any
  other in-flight call for that server first.
* **No restart loop.** One replacement per distinct revision, plus a session ceiling; the attempt is
  spent when the decision is made, so a replacement that cannot spawn is not retried either.
* **Never a shared endpoint.** A `url` entry is not a process this client spawned — a reconnect
  cannot change the code that endpoint serves — so it is reported and left alone.

One line per event, never per call:

```
[mcp-client] 'tortoise' is serving stale code (2 module(s) changed under it: tortoise.vector_write, tortoise.search_engine) — spawned as tortoise-mcp@1.2.3 — replaced the process (1 replacement(s) this session, now tortoise-mcp@1.2.3); the next call runs against the installed code
[mcp-client] 'tortoise' still reports stale code (revision 112432c3f13c, 1 module(s) changed under it: tortoise.vector_write) — NOT replacing again: this revision was already replaced once in this session, and replacing it a second time is the restart loop, not the fix
```

## Tests

```
npx tsx extensions/mcp-client/resolution.test.ts
npx tsx extensions/mcp-client/lifecycle.test.ts
npx tsx extensions/mcp-client/oauth.test.ts
npx tsx extensions/mcp-client/eager-retry.test.ts
npx tsx extensions/mcp-client/oauth-refresh.integration.test.ts
npx tsx extensions/mcp-client/served-revision.test.ts
npx tsx extensions/mcp-client/respawn.test.ts
npx tsx extensions/mcp-client/mcp-load.integration.test.ts
```

Run from the repo root — `resolution.test.ts` resolves `templates/.mcp.base.json`
via `process.cwd()`.