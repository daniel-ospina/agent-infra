---
title: Agent Infra graph routing
type: engineering
domain: capability
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-31
aboutSubjects: organisation-design-team
aboutObjects: issue-scoping, tortoise-graph-routing, mcp-client
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5127#issuecomment-8267862964 -->
# Agent Infra graph routing

**Team:** organisation-design-team · **Work item:** #5127 · **doc_status:** live

### Confirmed problem
A lane can authenticate to hosted Tortoise while targeting another graph by omission. The current agent-infra request carries neither project headers nor a graph argument. The cell's generic key refused the intended target on December 31. Confidence is high for this cell. A successful conflicting request under both narrowing headers would falsify header-only isolation. Keep the explicit argument and use a bound key.

### Alternatives and scope
A new bridge install duplicates #5076. Changing the shared template would redirect other consumers. Use the existing Tortoise project convention, plus explicit routing in the two managed MCP paths. This standard task covers runtime, configuration and lane instructions. The current owner request authorizes that work even though the graph lookup failed. No UI, database or ontology changes.

### Integration Surface Map

| Boundary | Test | Failure to detect |
|---|---|---|
| Caller checkout → project metadata | Temporary checkout, nested path, worktree and unrelated consumer | Wrong root, missing or conflicting route |
| Environment → HTTP | Inspect outgoing headers with dummy keys | Wrong credential, absent narrowing, untrusted destination |
| Shell/Python → hosted MCP | Record requests and simulate refusal | Missing graph on read, create or link, retry after denial |
| Pi layers → tool call | Exercise layer resolution and tool dispatch | Base fallback, conflicting outer or nested target |
| Research CLI → hosted REST | Inspect GET and POST with dummy keys | Alternate path to workspace default |

### Verification Plan
Exercise guards with negative controls, existing consumer suites and a scoped, read-only Goal probe. Treat service errors and missing permission as unavailable. Never retry without the graph. Keep the generic installer and other consumer wire contracts unchanged. Live read-back remains contingent on provisioning.

### Research
[Findings](https://github.com/daniel-ospina/agent-infra/issues/5127#issuecomment-8267862964) cover configuration, permissions and MCP contracts. Standard task research replaces the separate planning search. See Tortoise project_routing.py, mcp_auth.py and mcp_v2.py at the cited revision for headers, permission intersection and deferred tools.

### Wiring

| Producer | Consumer and effect |
|---|---|
| Agent Infra root package identity and .tortoise.json | Resolve from caller cwd to nearest checkout, independent of farmed script location. Validate the single read/write graph against the fixed Agent Infra ID. |
| Repo .mcp.json | Narrow hosted HTTP for config readers. Pi also checks the effective route before use, including missing/broken overlays. Leave templates/.mcp.base.json unchanged. |
| TORTOISE_AGENT_INFRA_API_KEY | Prefer scoped key on the hosted endpoint. A workspace key requires narrowing and explicit MCP graph. No credential switching after refusal. |
| Graph CLI and Pi | Send explicit graph on all scoped tool calls, reject conflicting requests before dispatch. Use hosted v2 on the scoped CLI path, preserve the other consumers' original requests. |
| AGENTS.md project section and lane preamble | Cover managed and externally configured hosts. Hosts ignoring repo config need a bound key or enforced explicit graph. |

### Task 1 — Route managed clients
**Intent:** Prevent cross-project memory contamination even with a default-bound key.
**Acceptance:** R1–R4 below. Verify requests before and after the change, including refusals with no fallback.
**Files:** `.tortoise.json`, `.mcp.json`, `scripts/tortoise-graph.sh`, `scripts/tortoise_graph_client.py`, `scripts/tortoise-memory.mjs`, `extensions/mcp-client/index.ts` and shared routing helper. Add tests in `tests/tortoise-graph-client/`, `scripts/tortoise-memory.test.mjs` and `extensions/mcp-client/resolution.test.ts`. Update `AGENTS.md` and `templates/LANE-BRIEF-PREAMBLE.md`.
1. Record fake transport calls and show the old clients fail the scoped assertions.
2. Apply the validated project route, credential precedence and refusal checks. Separate existing unscoped fixtures from the new scoped fixtures.
3. Run `bash tests/tortoise-graph-client/run.sh`, `node --test scripts/tortoise-memory.test.mjs`, `npx tsx extensions/mcp-client/resolution.test.ts`, and the protocol checks. Confirm green results and check the hosted Goal separately.

### Review Scope Contract
**Class:** code
- R1 Wrong read/write or credential → inspect MCP and REST requests, including both write steps and workspace keys.
- R2 Silent fallback → missing, malformed and conflicting graph tests, denied response, no second call.
- R3 Consumer regression → unchanged base config and unscoped fixture requests, including nested checkouts.
**Out of scope** — bridge installation, remaining #4605 verbs, unrelated defects and style.
**Acceptance:** All three risks have passing checks.

### Review Scope Contract
**Class:** protocol
- R4 Misleading lane instructions or shared base drift → materialization check and compare the instructions against the tested routing and provisioning steps.
**Out of scope** — rewriting shared rules.
**Acceptance:** The shared section stays intact and instructions never direct an unscoped fallback.

**Provisioning:** In Tortoise permission management mint a read/write API key bound only to Agent Infra (`g_21f41bcd658a4886b6f4ba7939`), set `TORTOISE_AGENT_INFRA_API_KEY` in the cell's mode-0600 `~/keys.env`, and keep the workspace key (`TORTOISE_MCP_API_KEY`/`TORTOISE_API_KEY`) provisioned there too for cell bring-up/verification and non-agent-infra consumers; then restart the lane.
