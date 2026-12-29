---
title: "Diagnose Codex owner-question hooks during setup"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-29
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-5070, owner-question
---

<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5070#issuecomment-8180199333 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->
# Diagnose Codex owner-question hooks during setup

**Confirmed problem** — At 646c353f5 the installer reports both hooks trusted for two all-zero digests before and after changing the Stop timeout from 10 to 17. Rejection of a stale digest at the same position would falsify the diagnosis. High confidence from the isolated CLI reproduction and the research below. Setup counts copies without reporting registration.

**Alternatives considered** — Starting an app server to query hooks adds startup effects. Duplicating Codex normalization ties setup to a particular release. Inspect local files instead and reserve current trust verification for Codex. Keep the existing registration exit code separate from trust and execution.

**Complexity + domains** — Standard task, Python and Bash. Configuration and architecture medium. No UI, database or ontology change.

### Integration Surface Map

| Input and output | Test layer | Failure modes |
| --- | --- | --- |
| User hooks.json and config.toml to installer JSON | Isolated CLI | Missing, duplicate, changed, disabled, malformed or unverifiable entries |
| Bootstrap to local check and stderr | Real setup in synthetic homes | Silent skip, inactive provider noise, user file writes, command execution or data leakage |

### Verification Plan

Exercise both sides of the provider guard and all registration outcomes. Compare fixture bytes and sentinel files. Run Python compilation, shell syntax, hook and workspace pytest suites and the existing offline bootstrap test. Confirm red controls against the original logic. No live events, alerts, settings, receipts or network probes.

**Research** — Rechecked [the issue research](https://github.com/daniel-ospina/agent-infra/issues/5070#issuecomment-8180199333) on 2026-12-29. Five of five rung 3 primary documents returned. [Codex discovery](https://github.com/openai/codex/blob/cfbdbdcc4a6308425c91e70d30fca332f1bdd530/codex-rs/hooks/src/engine/discovery.rs#L1127-L1144) compares the current normalized hash independently of enablement. [The key](https://github.com/openai/codex/blob/cfbdbdcc4a6308425c91e70d30fca332f1bdd530/codex-rs/hooks/src/lib.rs#L125-L134) identifies a position. [The hooks guide](https://developers.openai.com/codex/hooks/) describes review and feature switches. No applicable Tortoise activation decision found. Standard task research replaces the library pass.

### Wiring

| Consumer | Action |
| --- | --- |
| `tools/fleet/codex_owner_question_hook.py` | Use one local diagnostic for install results and install --check. Validate the expected command, type, timeout and multiplicity for both events. Read TOML when supported, including global hooks and legacy codex_hooks switches and individual state.enabled. Distinguish absent records, unverified hashes and unavailable inputs. Never infer trust or execution. Keep explicit install and uninstall mutations separate. |
| `pi-bootstrap/setup.sh` | For an existing Codex home use the checkout helper with the installed target path. Emit one bounded summary from known states only. Degrade to an advisory if the check fails. Do not run user commands or a provider. |
| `docs/ops/owner-question.md` | Explain the registration exit status and the limits of offline evidence. |

### Task 1 — Diagnose local registrations

**Intent:** Surface broken or unverified installations without altering authority.
**Acceptance:** Zero false ready reports, blocked setups or diagnostic side effects.
**Files:** Wiring above, `scripts/test_codex_owner_question_hook.py`, `scripts/test_owner_question_workspace.py` and `pi-bootstrap/tests/test-setup-no-nesting.sh`.

1. Replace the short-digest positive and exercise both CLI responses in the CI workspace suite. Seed inactive, missing, drifted and exactly registered homes across existing setup runs. Verify failures before implementation.
2. Implement the shared diagnostic and bootstrap advisory, then document how to check trust.
3. Run `python3 -m pytest -q scripts/test_codex_owner_question_hook.py scripts/test_owner_question_workspace.py` and `bash pi-bootstrap/tests/test-setup-no-nesting.sh` and require passes. Verify refusal branches with mutations.

### Review Scope Contract
**Class:** code

**Risk surface**

- R1 Incorrect registration status → CLI tests for missing, exact, duplicate, wrong command, type and timeout with foreign entries.
- R2 False trust or activation → CLI checks absent, short, same-position stale and plausible hashes, disabled state, malformed and unavailable inputs and unobserved execution. Require explicit install JSON to reject stale trust as well.
- R3 Unsafe or silent setup → real setup tests for inactive, missing and drifted registrations, redaction, nonexecution and preservation. Require one bounded advisory even with exact installed commands and a plausible stale hash. Check fallback and nonregular input behavior.

**Threat classes** — (not adversarial). This change diagnoses configuration and makes no enforcement or trust decision.
**Out of scope** — Runtime handler behavior, permission changes, other providers, admin and project layers, live verification, unrelated defects and prose preferences.
**Acceptance:** Every risk has its named evidence and no unresolved finding on that surface.
