---
name: tortoise-verify-chain
title: "tortoise-verify-chain"
doc_status: live
subjects.team: epistemic-team
created: 2026-07-18
description: Verify chain integrity across all product strategy gates. Runs the chain-integrity check (tortoise_graph_overview section="structure_check"), surfaces violations, and offers fix options.
type: capability
domain: capability
status: live
allowed-tools: mcp__tortoise__tortoise_graph_overview, mcp__tortoise__tortoise_create_entity, mcp__tortoise__tortoise_query
---
> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.

# tortoise:verify-chain

Verify that the product strategy chain (JTBD → useCase → userJourney → workflow → requirement) has no violations.

> **Tool surface (re-synced 2026-12-03, agent-infra#4303):** the chain-verify tools live
> on the in-repo MCP surface as ONE orientation handler, `tortoise_graph_overview` —
> `section="structure_check"` for Gate 0→4 chain integrity (orphans/dangling refs) and
> `section="structure"` for per-gate counts. #11609/#3883 retired `tortoise_check_structure`,
> `tortoise_summarize_structure` and `tortoise_validate_domain`; `tortoise_verify_chain` /
> `tortoise_get_chain_status` never existed. A call to any of those five now answers with a
> `RETIRED TOOL` notice or tool-not-found.

## Steps

1. Call `tortoise_graph_overview(section="structure")` to get summary counts per gate.
2. Call `tortoise_graph_overview(section="structure_check")` to get detailed chain violations
   (Gate 0→4 orphans, dangling references).
3. If clean: report "all chain integrity rules pass."
4. If violations found, for each violation:
   - Surface the affected Point ID and the rule that failed.
   - Offer to fix: create missing parent JTBD, add covered_use_cases, link requirement to workflow.
5. Optionally apply fixes via `tortoise_create_entity(type="point", …)` or other tools.

## Quality Gates

- **G1 (Static):** Verify that the graph context exists and has Points (`tortoise_query`).
- **G2 (Semantic):** If violations are found, classify severity: P0 (orphan useCase without JTBD parent) vs P2 (missing optional metadata).

## Error Handling

- If `tortoise_graph_overview(section="structure_check")` fails, report the error. Do not attempt fixes on a broken query.
---
> Continue following the workflow as mandated by this skill. Do not skip steps.
