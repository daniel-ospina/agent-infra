---
title: "Issue #3259 — fleet_tools farm parity + omission census"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-22
aboutSubjects: fleet-tools-farm, agent-infra
aboutObjects: agent-infra, issue-3259
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/3259#issuecomment-7934456877 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

# Issue #3259 — fleet_tools farm parity + omission census

## Confirmed problem

`pi-bootstrap/setup.sh:1249` farms `tools/fleet/*.py` from a hand-maintained
`fleet_tools=(...)` allowlist that has drifted from the directory it farms.
Four non-test shipped tools are omitted today — `dispatch_preflight.py`,
`fleet_snapshot.py`, `outcome_canary.py`, `successor_preflight.py` — so a
farm-only box gets no copy in `$DEST/scripts/fleet/`. The live cost is
`lane_liveness.py:600` importing `fleet_snapshot` and emitting
`UNMEASURED(fleet_snapshot.py not farmed beside this driver: No module named
'fleet_snapshot')` on every report. No repo-side gate detects the omission:
`check_fleet_tools_farmed` (test-setup-no-nesting.sh:2422) diffs only a
hard-limited subset, and the #4388 harness-dir census covers only
`scripts/orchestrator-harness/`.

Falsifier: if any missing file were deliberately unfarmed (a recorded decision
naming it), the census should pin it with a reason instead of farming it. None
is named in any array comment, `farm-retired.txt`, or census list, and the
farmed driver imports `fleet_snapshot` directly. Confidence: 95.

## Alternatives considered

1. **Chosen — farm all 14 + repo-side census.** Add the four names to the
   single-line `fleet_tools` array, add `check_fleet_tools_census` mirroring the
   #4388 harness census (every non-test `tools/fleet/*.py` is either in
   `fleet_tools` or in an explicit `FLEET_TOOLS_NOT_FARMED` decision list),
   generalize `check_fleet_tools_farmed` to iterate the array, and re-cut the
   producer pin for any newly-derived producer (`--cut`).
2. **Auto-glob `tools/fleet/*.py` at install time.** Removes the hand list, but
   `cell-install.sh`'s `FARM_LAYOUT` parser, farm-declaration snapshots and the
   retirement contract deliberately read the explicit arrays; auto-globbing
   changes the installer contract and removes the per-file decision record.
3. **Names-only fix.** Fixes today's four instances and lets the same omission
   recur on the next tool merged into `tools/fleet/`.
4. **Only extend `scripts/check-farm-drift.sh`.** It grades the deployed
   population; a file that was never farmed is absent from both sides and
   invisible (the exact gap measured in comment `issuecomment-7927073783`).

## Scope + integration surface

| Surface | Consumer | Test layer |
|---|---|---|
| `pi-bootstrap/setup.sh` `fleet_tools` single-line array | `setup.sh` farm loop; `cell-install.sh:1611` FARM_LAYOUT parser; `test-farm-unfarm.sh` `declared_set.py`; `test-cell-install.sh` `expected_farm_rows`; `test-setup-no-nesting.sh` farm summary/producer derivation | `test-setup-no-nesting.sh`, `test-farm-unfarm.sh`, `test-cell-install.sh` |
| `pi-bootstrap/tests/test-setup-no-nesting.sh` new census + probes | `scripts/run-bash-shards.sh` auto-discovers `pi-bootstrap/tests/*.sh` | suite itself + synthetic-tree probes |
| `LANE_PRODUCERS_CANONICAL` pin | `check_producer_population` in same suite | re-cut via `--cut`, then suite |

Out of scope (recorded decisions/closed): `admin-merge.sh` is already farmed in
`merge_gate_srcs` (#3531); `cell-remote-dispatch.sh` is already pinned in
`HARNESS_DIR_NOT_FARMED` (#4388); `capacity.sh` remains deliberately unfarmed
(`HARNESS_DIR_NOT_FARMED`) — `fleet_snapshot.py` resolves its box-metrics probe
from sibling `scripts/orchestrator-harness/capacity.sh` (or `FLEET_CAPACITY_SH`),
not from `$O`, so that section stays honestly `UNMEASURED` on a farm-only box
unless the env var supplies a path; the fixing target (dispatch population) is
imported directly and does not use `capacity.sh`.

## Wiring

| Thing | Call site / importer / consumer | What it does there |
|---|---|---|
| `fleet_tools` array | `pi-bootstrap/setup.sh:1252` copy loop | copies each `tools/fleet/<base>` to `$DEST/scripts/fleet/<base>` |
| `fleet_tools` array | `pi-bootstrap/cell-install.sh:1611` and its python array parser | maps `fleet_tools` to `tools/fleet` → `scripts/fleet` on cells |
| `fleet_tools` array | `pi-bootstrap/tests/test-farm-unfarm.sh` `declared_set.py` LAYOUT | computes declared farm set for retirement |
| `fleet_tools` array | `pi-bootstrap/tests/test-cell-install.sh:215` `expected_farm_rows` | independent expected cell farm set |
| `fleet_tools` array | `pi-bootstrap/tests/test-setup-no-nesting.sh` `farm_array_entries`, summary derivation, `check_fleet_tools_farmed`, `FARM_ARRAYS` | parses declared tools, asserts count/names, producer derivation roots |
| `fleet_snapshot.py` | `tools/fleet/lane_liveness.py:600` `.dispatch_rows()` | dispatch population enumeration |
| `outcome_canary.py` `safe-send.sh` literal | `derive_lane_producers` F3 scan (`test-setup-no-nesting.sh`) | derives `script:safe-send.sh` once this file is farmed → pin re-cut |
| new census functions | main run + synthetic probes in `test-setup-no-nesting.sh` | fail CI by name when a tool is undecided/stale |

## Implementation steps

1. `pi-bootstrap/setup.sh`: append `dispatch_preflight.py fleet_snapshot.py
   outcome_canary.py successor_preflight.py` to `fleet_tools` (single line);
   document the invariant and the deliberate `capacity.sh` limitation in the
   block comment (farmed copy resolves sibling
   `scripts/orchestrator-harness/capacity.sh` or `FLEET_CAPACITY_SH`, never
   `$O`); update the `scripts/fleet farm: N copied (...)` summary to
   include the four hyphenated names.
2. `pi-bootstrap/tests/test-setup-no-nesting.sh`:
   - add `FLEET_TOOLS_NOT_FARMED=""` with format/reason comment;
   - add `derive_fleet_tools_census` (non-test `*.py`, excluding `*.test.py`
     and `test_*.py`, directory glob only), `_fleet_tools_declared`,
     `check_fleet_tools_census` (undecided fail by name, stale pin fail,
     declared-but-missing fail, declared+pinned contradiction fail, non-empty
     census floor, `ok:` gated on `bad==0` without requiring a non-empty pin
     list);
   - add synthetic probes (undeclared fails by name; `*.test.py` and
     `test_*.py` excluded; pinned passes; stale pin fails; declared-but-missing
     fails; declared+pinned contradiction fails by name; empty/tests-only and
     missing-directory populations fail; clean pinned-empty run still prints its
     `ok:` line; a mutated deployed copy makes the generalized
     `check_fleet_tools_farmed` byte-diff fail by name);
   - invoke `check_fleet_tools_census "$ROOT" "run1"`;
   - generalize `check_fleet_tools_farmed` to loop over
     `farm_array_entries fleet_tools` (fail loudly on empty) and diff every
     declared copy against the repo copy, preserving the `--help` import smoke
     check; extend run2's stale-farm mutation fixture to mutate/verify every
     declared fleet tool (derived from the array, not the old 4-name list).
3. Run `test-setup-no-nesting.sh`; if producer census reports
   `script:safe-send.sh` added, re-cut `LANE_PRODUCERS_CANONICAL` with
   `bash pi-bootstrap/tests/test-setup-no-nesting.sh --cut` and update the
   re-cut provenance comment.
4. Run `test-setup-no-nesting.sh`, `test-farm-unfarm.sh`,
   `test-cell-install.sh`, and focused `tools/fleet` tool tests; verify all
   green.
5. Commit/push, open PR `Closes #3259`, run fresh-context code review and
   record head-bound attestation, wait for CI.

## Review Scope Contract

**Class:** gate-enforcement

**Risk surface**
- R1 Adding four names to `fleet_tools` changes the producer population (new
  farm roots) → caught by `test-setup-no-nesting.sh` `check_producer_population`
  (`ADDED: script:safe-send.sh`), fixed by `--cut` re-pin.
- R2 Census misclassifies test files (`*.test.py`, `test_*.py`, e.g.
  `test_remote_dispatch.py`) as shipped tools → caught by the test-exclusion
  probe and real-tree census.
- R3 Census passes vacuously on an empty/unreadable population or a missing
  directory → caught by directory/empty-floor failures and empty/tests-only +
  missing-directory probes.
- R4 Copied harness census `n_pinned > 0` gate suppresses the clean line when
  `FLEET_TOOLS_NOT_FARMED` is empty → gate `ok:` on `bad==0 && n_census>0 &&
  n_declared>0`, pinned by a clean-run stdout probe.
- R5 `fleet_tools` wraps across lines or omits declared/copied names → caught
  by `farm_array_entries` single-line parse, summary assertion, and
  declared-but-missing census arm.
- R6 Independent parsers/snapshots (`cell-install`, `test-farm-unfarm`,
  `test-cell-install`) disagree or reject the new array contents → caught by
  running those suites.

**Threat classes**
- T1 A new non-test `tools/fleet/*.py` lands in neither `fleet_tools` nor
  `FLEET_TOOLS_NOT_FARMED` → census fails by name.
- T2 An exclusion-list entry outlives its file/reason → stale-pin arm fails.
- T3 A tool is both farm-declared and exclusion-pinned → contradiction arm
  fails (one decision, not two).
- T4 Census population collapses (empty dir/tests-only) → non-vacuity floors
  fail, never 0/0 clean.
- T5 A declared tool has no source file or a farmed copy differs from repo →
  declared-but-missing arm / generalized byte-diff fails, both pinned by probes.

**Out of scope — must NOT be raised**
- pre-existing defects outside the diff · prose/style preferences with no
  behaviour change · architectures the plan did not propose (e.g. auto-globbing
  the farm) · incidental test/fixture shape · farming `capacity.sh` (recorded
  decision in `HARNESS_DIR_NOT_FARMED`).

**Acceptance:** every `R<n>` has its named evidence, every declared `T<n>`
covered by a test + green suite, no open item on the declared surface.
