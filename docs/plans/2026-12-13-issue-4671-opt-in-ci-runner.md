---
title: Opt-in CI runner selection
type: engineering
domain: operations
doc_status: live
created: 2026-12-13
subjects.team: organisation-design-team
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, premise-labs
---
<!-- research-path: §Research -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

## Opt-in CI runner selection for #4671

> **For Pi:** Use `executing-plans` to implement this plan task by task.

**Team:** organisation-design-team

**Goal:** Allow Premise Labs to queue six checks on one dedicated runner while
preserving other consumers' defaults.

**Architecture:** Follow the [owner decision][ruling]. Add a JSON array input
named `runner-labels` with default `["ubuntu-latest"]` to the shared workflows.
Decode it in each job. Keep the default manifest version at v0.1.3. Only a
regular `.agent-infra-ci-ref` file matching the manifest's opt-in version
selects v0.1.4. Reject invalid markers. This avoids breaking Tortoise with a
global bump or duplicating shared jobs in Premise Labs.

[ruling]: https://github.com/daniel-ospina/premise-labs/issues/635#issuecomment-7680868388

## Research

See the [decision and evidence for #4671][research].

[research]: https://github.com/daniel-ospina/agent-infra/issues/4671#issuecomment-7680907986

## Implementation

The marker must contain exactly the approved ref, optionally followed by
one LF or CRLF. Reject any other whitespace or additional lines.

### Integration Surface Map

| Boundary | Contract | Verification |
| --- | --- | --- |
| Caller to workflow | Default or cumulative labels | YAML and template tests |
| Manifest to consumer | One exact pin per checkout | CLI drift fixtures |
| GitHub to cell | All six checks on cell 5 | Fresh consumer run |

### Verification Plan

Use Node for configuration tests and the CLI for integration. Compare both
source templates with their committed copies. Reject a malformed or mismatched
opt-in. Preserve job conditions, permissions and timeouts. No database or UI
changes.

### Wiring

| Caller | Change |
| --- | --- |
| Docs and Python templates | Sync into the published workflows |
| Drift workflow | Use the same input on main |
| Agent-infra CLI | Derive the pin from the manifest and optional marker |
| #635 shared calls | Pass `runner-labels` to all three workflows |
| #635 release | Pin docs and Python to v0.1.4 and keep drift-check@main |
| #635 direct jobs | Literal `runs-on` lists for python-tests-39, shell-checks |
| Python 3.9 | Retain Ubuntu 24.04 |

Consumer acceptance requires the label list
`["self-hosted","Linux","X64","premise-labs-cell5","ubuntu-24.04"]` on all five
declarations, including the explicit `self-hosted` requirement. Verify runner
identity for drift, Markdown lint, link check, Python 3.12, Python 3.9 and shell
checks in one fresh run. The consumer PR owns this wiring and verification.

### Task 1 — Implement and test the selector

**Intent:** Keep registration and workflow routing independent.
**Acceptance:** All seven jobs honor the input, existing callers remain valid
and incorrect pins fail.
**Files:**

- Modify the docs and Python templates and materialized workflows, drift
  workflow, `manifest.json`, `bin/agent-infra.js` and
  `scripts/ci-ref-check.cjs`.
- Test in `scripts/ci-ref-check.test.mjs`.

1. Write failing cases. Run `node scripts/ci-ref-check.test.mjs`.
2. Wire the selector and validate the marker. Run `bash
scripts/sync-ci-workflows.sh`.
3. Repeat the tests, check YAML, run drift fixtures and verify the consumer
   after tagging the reviewed merge.

### Review Scope Contract

**Class:** code

- R1 Default or explicit routing changes unexpectedly. Test all seven job
  definitions, JSON decoding and template parity. In #635 assert the exact
  labels including self-hosted and ubuntu-24.04 for every call and direct job,
  and exercise Python 3.9.
- R2 A caller can bypass drift checks. Test omitted, valid, malformed and
  symlink markers, stale pins and mixed versions in the CLI.
- R3 Other callers break. Exercise the existing default fixture and the
  unchanged default manifest pins.
- R4 Preserve agent-infra's required-check reservation. Only the seven
  shared jobs may use the exact selector, with the original default.
  Reject local overrides, additional labels and unapproved jobs or files
  in `tests/required-check-reservation/`. Verify the existing suite and
  its discriminating self-test alongside new negative cases.

**Acceptance:** Every risk has passing evidence. Exclude unrelated baseline
failures and editorial preferences.
