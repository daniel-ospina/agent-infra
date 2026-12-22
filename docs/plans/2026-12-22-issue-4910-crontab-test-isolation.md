<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4910#issuecomment-7934747204 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->

# runner_autoscale scheduler fail-closed test isolation (#4910)

**Goal:** Make `scripts/orchestrator-harness/runner_autoscale.test.py` fail closed on every host scheduler surface (crontab, launchd, systemd) so no test can invoke or mutate the operator's real scheduler, and add a guard test that proves the stubs are installed and mutation attempts are refused loudly.

**Team:** organisation-design-team
**Role:** lane

**Architecture:** The suite already pins `RUNNER_AUTOSCALE_HOME`, `RUNNER_AUTOSCALE_ORPHAN_REAPER_INSTALLER` and `RUNNER_AUTOSCALE_SYSTEM_UNIT_DIR` at import (`runner_autoscale.test.py:203-239`). Extend that import-time fail-closed guard to scheduler binaries: create a private guard directory with executable shell stubs for `crontab`, `launchctl` and `systemctl`, prepend it to `PATH`, and set `RUNNER_AUTOSCALE_CRONTAB` to the `crontab` stub. The `crontab` stub allows only the benign read `-l` (returns "no crontab" rc 1), refuses every mutation (`-`, file argument, anything else) with exit 99 and a logged `TEST VIOLATION`; `launchctl` and `systemctl` refuse unconditionally (99) because tests that need them must use the per-Box seams (`RUNNER_AUTOSCALE_SYSTEMCTL`). `run_tests()` checks the violation log after every case and fails the case if any invocation escaped to the guard. A new T74 guard test proves the invariants non-vacuously.

**Tech Stack:** Python 3.12 stdlib test runner; bash stubs in a temp guard directory.

### Integration Surface Map

| Surface | Read/write | Harness seam | Test layer | Failure mode guarded |
|---|---|---|---|---|
| `crontab` executable | read (`-l`) + potential write | `RUNNER_AUTOSCALE_CRONTAB` env + `PATH` guard | runner_autoscale.test.py T74 + per-case violation check | test writes a live cron entry to host crontab |
| `systemctl` executable | mutation (`restart`/`enable`) | `RUNNER_AUTOSCALE_SYSTEMCTL` Box seam + `PATH` guard | runner_autoscale.test.py T72/T73 + T74 | test reaches host systemd manager instead of fixture |
| `launchctl` executable | host LaunchAgent mutation | `PATH` guard (tool invokes no launchctl directly) | runner_autoscale.test.py T74 | future test calls host launchd |
| `RUNNER_AUTOSCALE_HOME` / unit dirs | read/write fixtures | import-time pins + `Box` fixture | existing T17-T23/T35 | test reads/writes host unit/plist dirs |

### Verification Plan

- Full agent-infra runner_autoscale suite: `bash scripts/orchestrator-harness/runner_autoscale.test.sh` (plain + mutations).
- Focused guard case: `python3.12 scripts/orchestrator-harness/runner_autoscale.test.py --mutations` → T74 control green.
- Negative/mutation proof: temporarily neutralize the guard test's expectation / remove the stub wiring and show T74 or a host-crontab canary fails; restore.
- Host `crontab -l` byte-identical before/after if `crontab` is present on host (no write path).

### Steps

1. Add import-time scheduler guard directory/stubs (`crontab`, `launchctl`, `systemctl`) after the existing import-time pins in `scripts/orchestrator-harness/runner_autoscale.test.py`; pin `RUNNER_AUTOSCALE_CRONTAB` and prepend the guard dir to `PATH`; register `atexit` cleanup.
2. Add `RUNNER_AUTOSCALE_CRONTAB` to `Box.env` so a subprocess never inherits an unpinned crontab path; update header hermeticity note.
3. Add `_scheduler_violations()` helper and have `run_tests()` consume/check it after each case so any violation fails that case loudly.
4. Add `@test("T74 ...")` guard case: asserts `shutil.which` resolves the three guard stubs, `RUNNER_AUTOSCALE_CRONTAB` is the guard, benign `crontab -l` succeeds without violation, absolute and bare-PATH mutation attempts (`crontab -`, `launchctl bootstrap`, `systemctl enable --now`) return 99 and log `TEST VIOLATION` to an override file, a synthetic leaky case fails `run_tests()` while a clean one passes, the default gate crontab arm works with the env seam unset, and cleanup uses `_force_rmtree`.
5. Run the full suite with `--mutations` until green; verify T74 FAILS when the guard is disabled (mutation proof), then restore.
6. Commit and push; open PR `Closes #4910`; fresh-context code review, record evidence at final head, wait/check CI.

### Review Scope Contract
**Class:** code
**Risk surface** — what this change can break, each with the check that would catch it:
- R1 The guard test's PATH prepend breaks a suite that legitimately resolves `systemctl`/`launchctl` from the host → caught by full `runner_autoscale.test.sh` (plain + mutations), which exercises every case.
- R2 A test in the suite actually attempts a scheduler mutation and is now silently swallowed → caught by the per-case violation-log check (T74 seeds a synthetic leaky case and asserts `run_tests()` FAILS it, a clean case passes, and the helper consumes a seeded entry), the loud exit-99 stub stderr, and `run_tests()` failing the case on any pre-case or in-case entry.
- R3 The guard test is vacuous (passes because the stubs are never wired) → caught by T74 invoking each stub and asserting rc 99 + violation record, and by the mutation proof removing the pins.
- R4 The guard introduces an import-time write into the checkout → caught by existing T53 (asserts no new bytecode under the module dir); cleanup goes through `_force_rmtree` (loud on failure, same path T54 pins) for the probe/home dirs and the import-time atexit guard dir.

**Out of scope — must NOT be raised** (note, file, do not chase):
- pre-existing defects outside the diff · style/prose preference with no behaviour change
- architectures the plan did not propose · incidental test/fixture shape
- the sibling tortoise repo's schedule-installer pytest suite (separate repo/PR)

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.
